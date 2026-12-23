#if os(Linux)
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import CKernovaAgentVersion
// Apple's Dispatch marks its source protocols `Sendable`; swift-corelibs-libdispatch does not.
@preconcurrency import Dispatch
import KernovaAgentCore
import KernovaAgentInstall
import KernovaAgentRuntime
import KernovaConsole
import KernovaDigest
import KernovaFileTree
import KernovaItemTransfer
import KernovaLogging
import KernovaPlatformLinux
import KernovaStaging
import KernovaSynchronization

/// The process: parses the command, then runs a peer until it stops for good, or answers and exits.
enum AgentShell {
    private static let logger = KernovaLogger(subsystem: "app.kernova.agent", category: "Agent")
    /// The queue the shell's own work runs on.
    private static let queue = DispatchQueue(label: "app.kernova.agent.shell")
    /// What the process holds for as long as it runs.
    private static let held = Locked<Held>(Held())

    /// The peer's dialer: `UnansweredDialer` in a build `Tools/install-linux-guest-agent.sh` gives the
    /// hang-before-Hello fault, from `KERNOVA_AGENT_FAULT`, Debug only.
    private static var dialer: any TransportDialer {
        #if KERNOVA_AGENT_FAULT_HANG_BEFORE_HELLO
        UnansweredDialer(logger: logger)
        #else
        LinuxVsockDialer()
        #endif
    }

    private struct Held: Sendable {
        var runtime: PeerAgentRuntime?
        var clipboard: X11ClipboardOwner?
        var drag: X11DragOwner?
        var bus: DBusBusConnection?
        var watcher: LogindPeerStateWatcher?
        var termination: (any DispatchSourceSignal)?
    }

    static func main(_ arguments: [String]) -> Never {
        guard let command = AgentCommand.parse(Array(arguments.dropFirst())) else {
            Console.notice(AgentCommand.usage)
            exit(64)  // EX_USAGE
        }
        let label = String(cString: kernova_agent_version_label())
        switch command {
        case .version:
            Console.out(label)
            exit(0)
        case .selfTest:
            selfTest(label: label)
        case .session:
            runPeer(.sessionPeer, label: label)
        case .system:
            runPeer(.systemPeer, label: label)
        case .install(let request):
            runInstaller(request, uninstalling: false, label: label)
        case .uninstall(let request):
            runInstaller(request, uninstalling: true, label: label)
        case .rollbackCheck(let scope):
            runRollbackCheck(scope)
        }
    }

    /// The status a peer exits with to relaunch: its unit's `RestartForceExitStatus=` (EX_TEMPFAIL).
    static let relaunchStatus: Int32 = 75

    /// Prints what this binary would claim, so an installer can tell a staged payload runs here.
    private static func selfTest(label: String) -> Never {
        do throws(LinuxIdentityError) {
            let claim = try LinuxIdentity.current(role: .sessionPeer, versionLabel: label)
            Console.out("version: \(claim.versionLabel)")
            Console.out("payload-sha256: \(lowercaseHex(claim.payloadHash))")
            Console.out("scope: \(claim.scope)")
            Console.out("architecture: \(claim.architecture)")
            Console.out("os: \(claim.osDistribution) \(claim.osVersion)")
            Console.out("kernel: \(claim.osBuild)")
            exit(0)
        } catch {
            Console.notice("kernova-agent: cannot read its own executable: \(error)")
            exit(1)
        }
    }

    /// Runs the peer for `role`: reads its identity, then holds a connection to the host through
    /// `PeerAgentRuntime` for as long as logind gives it a session to serve, forwarding its own records
    /// when the host's policy turns LOGS on, and, as the session peer, landing what the host drops in the
    /// user's download directory and showing it in the file manager, sharing a GNOME desktop's clipboard, offering
    /// the host the drags of files that start on it, and setting the desktop's scale to the one the host states.
    private static func runPeer(_ role: PeerRole, label: String) -> Never {
        // First, so every record the process makes reaches the ring, the start notice included.
        let logs = LogForwarding()
        KernovaLogger.bootstrapProcessSink(logs.sink)
        // A message of its own, so every record that interpolates it prints it.
        let name: LogMessage = role == .systemPeer ? "system" : "session"
        let claim: PeerClaim
        do throws(LinuxIdentityError) {
            claim = try LinuxIdentity.current(role: role, versionLabel: label)
        } catch {
            fail("The \(name) peer cannot read its own executable: \(String(describing: error), privacy: .public)")
        }
        logger.log(
            .notice,
            """
            The \(name) peer \(label, privacy: .public) starts, scope \
            \(String(describing: claim.scope), privacy: .public), payload \(lowercaseHex(claim.payloadHash), privacy: .public)
            """)
        let bus: DBusBusConnection
        do throws(DBusConnectError) {
            // The session state is read over this connection alone, so once it ends the process exits and its
            // unit's restart connects and reads again.
            bus = try DBusBusConnection(bus: .system) { reason in
                end(failing: "The \(name) peer's system bus ended: \(String(describing: reason), privacy: .public)")
            }
        } catch {
            fail("The \(name) peer cannot reach the system bus: \(String(describing: error), privacy: .public)")
        }
        held.withLock { $0.bus = bus }
        let logind = Logind(connection: bus)
        let update = updateInstaller(scope: claim.scope, label: label)
        let environment = ProcessInfo.processInfo.environment
        let display = role == .sessionPeer ? gnomeDisplay(environment) : nil
        let clipboard = display.flatMap { clipboardOwner($0, environment) }
        let drag = display.map(dragOwner)
        held.withLock {
            $0.clipboard = clipboard
            $0.drag = drag
        }
        // Dials nothing until the watcher's first state.
        let runtime = PeerAgentRuntime(
            claim: claim, state: nil, logs: logs, update: update,
            items: role == .sessionPeer ? sessionItems(environment, clipboard: clipboard, drag: drag) : nil,
            displayScale: GNOMEDisplayScale.support(
                role: role, environment: environment,
                connectionLost: { end(failing: "The session peer's session bus ended") }), dialer: dialer,
            scheduler: SystemScheduler(), logger: logger,
            handlers: PeerAgentRuntime.Handlers(
                event: { event in
                    // A PolicyUpdate follows the host's Hello: this version is connected, so it keeps itself.
                    if case .role(.policyReceived) = event { update?.confirm() }
                },
                stop: { reason in
                    logger.log(.notice, "The peer stops for good: \(String(describing: reason), privacy: .public)")
                    exit(0)
                }))
        held.withLock { $0.runtime = runtime }
        installTermination()
        runtime.start()

        // Its own queue: a logind read can block for the bus's reply timeout, and SIGTERM must not wait on it.
        let watchQueue = DispatchQueue(label: "app.kernova.agent.logind")
        let apply: @Sendable (Result<PeerSessionState?, DBusServiceError>) -> Void = { result in
            switch result {
            case .success(let state):
                logState(state, role: role)
                runtime.setPeerState(state)
                clipboard?.consoleChanged(state?.console == .on)
            case .failure(let error):
                // A change that would reread may never come — a headless guest's seat0 can stay as it is — so
                // rather than report a state it could not read, the process exits and its unit's restart reads again.
                end(failing: "The \(name) peer cannot read its session: \(String(describing: error), privacy: .public)")
            }
        }
        do throws(DBusServiceError) {
            let watcher =
                role == .sessionPeer
                ? try LogindPeerStateWatcher.sessionPeer(logind, uid: getuid(), on: watchQueue, apply)
                : try LogindPeerStateWatcher.systemPeer(logind, on: watchQueue, apply)
            held.withLock { $0.watcher = watcher }
        } catch {
            end(failing: "The \(name) peer cannot follow its session: \(String(describing: error), privacy: .public)")
        }
        dispatchMain()
    }

    /// What the session peer serves of the item features: DROP, landing each drop in the download directory
    /// `environment`'s user directories name as it arrives, and showing what landed in the file manager; and CLIPBOARD
    /// where `clipboard` owns it, and DRAG where `drag` does.
    private static func sessionItems(
        _ environment: [String: String], clipboard: X11ClipboardOwner?, drag: X11DragOwner?
    ) -> SessionPeerItems {
        SessionPeerItems(
            fileSystem: POSIXTreeFileSystem(), subsystem: "app.kernova.agent",
            dropFolder: { XDGDirectories.download(environment: environment) },
            dropLanded: { drop in revealQueue.async { reveal(drop) } },
            owners: { calls in
                ItemFeatureOwners(clipboard: clipboard?.owner(calls: calls), drag: drag?.owner(calls: calls))
            })
    }

    /// Whether `environment`'s `XDG_CURRENT_DESKTOP` names a GNOME desktop.
    static func isGNOME(_ environment: [String: String]) -> Bool {
        (environment["XDG_CURRENT_DESKTOP"] ?? "").split(separator: ":").contains("GNOME")
    }

    /// The X11 display of the GNOME desktop `environment` names, which CLIPBOARD and DRAG connect to; nil elsewhere,
    /// which leaves both absent, and a record says why.
    private static func gnomeDisplay(_ environment: [String: String]) -> X11Display? {
        func unavailable(_ reason: String) -> X11Display? {
            logger.log(.notice, "Clipboard sharing and drag out are unavailable: \(reason, privacy: .public)")
            return nil
        }
        let desktops = environment["XDG_CURRENT_DESKTOP"] ?? ""
        // KWin and wlroots refuse an unfocused X11 client a Wayland application's copy, which Mutter serves it
        // (docs/research/2026-12-06-linux-background-clipboard.md).
        guard isGNOME(environment) else {
            return unavailable("XDG_CURRENT_DESKTOP '\(desktops)' names no GNOME desktop")
        }
        guard let display = environment["DISPLAY"], !display.isEmpty else { return unavailable("DISPLAY is not set") }
        guard let authority = environment["XAUTHORITY"], !authority.isEmpty else {
            return unavailable("XAUTHORITY is not set")
        }
        return X11Display(name: display, authority: authority)
    }

    /// CLIPBOARD's owner on `display`, where `environment` names a cache directory to stage the host's clipboard in,
    /// whose staging an exited peer left it reclaims; nil without one, which leaves CLIPBOARD absent. One record says
    /// which.
    private static func clipboardOwner(_ display: X11Display, _ environment: [String: String]) -> X11ClipboardOwner? {
        guard let cache = XDGDirectories.cacheHome(environment: environment) else {
            logger.log(.notice, "Clipboard sharing is unavailable: neither XDG_CACHE_HOME nor HOME is set")
            return nil
        }
        let stagingRoot = ProcessStagingRoot(
            parent: URL(fileURLWithPath: cache + "/kernova-agent/clipboard-staging", isDirectory: true))
        stagingRoot.reclaimAbandonedRoots()
        logger.log(
            .notice,
            "Clipboard sharing connects to X11 display \(display.name, privacy: .public) once the host turns it on")
        return X11ClipboardOwner(
            display: display, stagingRoot: stagingRoot,
            folderParent: XDGDirectories.runtimeDirectory(environment: environment).map {
                URL(fileURLWithPath: $0 + "/kernova-agent/clipboard", isDirectory: true)
            },
            connectionLost: { end(failing: "The session peer's X11 connection ended") },
            folderLost: { end(failing: "The clipboard folder's FUSE mount ended") })
    }

    /// DRAG's owner on `display`.
    private static func dragOwner(_ display: X11Display) -> X11DragOwner {
        logger.log(
            .notice, "Drag out connects to X11 display \(display.name, privacy: .public) once the host turns it on")
        return X11DragOwner(
            display: display, connectionLost: { end(failing: "The session peer's X11 connection ended") })
    }

    /// Where a drop's reveal runs: its call waits on the file manager, which the bus may first have to start.
    private static let revealQueue = DispatchQueue(label: "app.kernova.agent.reveal")

    /// Opens one view of the folder `drop` landed in, in the file manager on the user's session bus: its one item
    /// selected, or the folder's contents when it landed several. Where no file manager answers, the reveal is
    /// absent: one record says why.
    private static func reveal(_ drop: LandedDrop) {
        let bus: DBusBusConnection
        do throws(DBusConnectError) {
            bus = try DBusBusConnection(bus: .user) { _ in }
        } catch {
            return logger.log(
                .error, "Cannot reach the session bus to show a drop: \(String(describing: error), privacy: .public)")
        }
        do throws(DBusServiceError) {
            let fileManager = FileManager1(connection: bus)
            if drop.names.count == 1 {
                try fileManager.showItem(drop.paths[0])
            } else {
                try fileManager.showFolder(drop.folder)
            }
        } catch {
            logger.log(.notice, "No file manager showed a drop: \(String(describing: error), privacy: .public)")
        }
    }

    /// The installer of the install this executable runs from; nil when it runs from none, as a development
    /// build run in place does, which then advertises UPDATE absent.
    private static func updateInstaller(scope: InstallScope, label: String) -> SlotUpdateInstaller? {
        guard scope != .unspecified, let running = LinuxIdentity.runningSlot() else { return nil }
        let root: SlotRoot
        do throws(SlotRoot.Failure) {
            root = try SlotRoot(path: running.root)
        } catch {
            logger.log(.error, "Cannot open the install's root: \(String(describing: error), privacy: .public)")
            return nil
        }
        return SlotUpdateInstaller(
            root: root, runningSlot: running.slot, lander: ExecutableLander(), logger: logger,
            onSwitched: {
                logger.log(.notice, "The peer relaunches into the update")
                end(relaunchStatus)
            },
            onConfirmed: {
                if scope == .user { refreshUserUnits(root: running.root, label: label) }
            })
    }

    /// Rewrites the user scope's units and autostart entry that differ from what this binary writes, logging
    /// each one it wrote.
    private static func refreshUserUnits(root: String, label: String) {
        let environment = ProcessInfo.processInfo.environment
        guard let config = XDGDirectories.configHome(environment: environment) else {
            return logger.log(.error, "Cannot rewrite the user units: neither XDG_CONFIG_HOME nor HOME is set")
        }
        // The path the install wrote the units with, from the manager's environment this service shares.
        let layout = InstallLayout.user(
            root: LinuxIdentity.userInstallRoot(environment: environment) ?? root, configHome: config)
        let installer = LinuxInstall.installer(stagingRoot: "", runsSystemd: true, label: label, account: nil)
        do throws(Installer.Failure) {
            let written = try installer.run(.refreshUnits(layout))
            if !written.isEmpty {
                logger.log(
                    .notice,
                    "Rewrote the user units for this version: \(written.joined(separator: ", "), privacy: .public)")
            }
        } catch {
            logger.log(.error, "Cannot rewrite the user units: \(String(describing: error), privacy: .public)")
        }
    }

    /// Runs the rollback check once for `scope`'s install, the one this executable sits in, then exits: 0
    /// when it ran, 1 when it failed.
    private static func runRollbackCheck(_ scope: InstallScope) -> Never {
        guard let running = LinuxIdentity.runningSlot() else {
            Console.notice("kernova-agent: rollback-check runs only from an installed slot")
            exit(1)
        }
        let root: SlotRoot
        do throws(SlotRoot.Failure) {
            root = try SlotRoot(path: running.root)
        } catch {
            fail("The rollback check failed: \(String(describing: error), privacy: .public)")
        }
        let check = RollbackCheck(
            root: root, serviceManager: SystemdServiceManager(scope: scope),
            kill: { pid in _ = kill(pid_t(pid), SIGKILL) })
        exit(check.run(logger: logger) ? 0 : 1)
    }

    private static func logState(_ state: PeerSessionState?, role: PeerRole) {
        guard let state else {
            return logger.log(.notice, "The user has no display session: the session peer waits for one")
        }
        let session = role == .sessionPeer ? state.sessionID : state.consoleSessionID
        logger.log(
            .notice,
            """
            Session state: console \(String(describing: state.console), privacy: .public), session \
            \(session.isEmpty ? "none" : session, privacy: .public)
            """)
    }

    /// On SIGTERM — systemd's stop — ends the process with status 0.
    private static func installTermination() {
        // No SIG_IGN first, as on Darwin: Linux's libdispatch installs its own disposition when the source
        // registers, and ignoring the signal until then would drop a SIGTERM that arrives in between.
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        source.setEventHandler { end(0) }
        source.resume()
        held.withLock { $0.termination = source }
    }

    /// Ends the process with `status`: once it holds a runtime, through its close, which closes the connection
    /// with `SHUTTING_DOWN` and removes what a pull landed and did not publish, then the clipboard's, which gives up
    /// what it published on the X11 display, and drag out's; at once before.
    private static func end(_ status: Int32) {
        let (runtime, clipboard, drag) = held.withLock { ($0.runtime, $0.clipboard, $0.drag) }
        guard let runtime else { exit(status) }
        runtime.close {
            let closeDrag: @Sendable () -> Void = {
                guard let drag else { exit(status) }
                drag.close { exit(status) }
            }
            guard let clipboard else { return closeDrag() }
            clipboard.close(then: closeDrag)
        }
    }

    /// Logs `message` as an error, then ends the process with status 1.
    private static func end(failing message: LogMessage) {
        logger.log(.error, message)
        end(1)
    }

    /// Logs `message` as an error, then exits 1: for a failure before the process holds a runtime.
    private static func fail(_ message: LogMessage) -> Never {
        logger.log(.error, message)
        exit(1)
    }
}
#endif
