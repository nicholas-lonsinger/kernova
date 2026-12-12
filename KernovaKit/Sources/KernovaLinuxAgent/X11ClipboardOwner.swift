#if os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// Apple's Dispatch marks `DispatchQueue` `Sendable`; swift-corelibs-libdispatch does not.
@preconcurrency import Dispatch
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaClipboardItems
import KernovaFUSE
import KernovaItemTransfer
import KernovaLogging
import KernovaStaging
import KernovaSynchronization
import KernovaWire
import KernovaX11Clipboard

/// CLIPBOARD's owner on the session peer of a desktop with an X11 display: the session peer's clipboard over that
/// display's CLIPBOARD, which it connects to once, when CLIPBOARD first becomes usable on the connection to the host —
/// on a Wayland desktop that starts its X server, Xwayland, where it is not running — and keeps for the life of the
/// process, with the folder the host's files are pasted from, mounted then too. A connect that fails advertises
/// CLIPBOARD absent `MISSING_OS_COMPONENT` for the life of the process; a mount that fails leaves the host's files
/// unpublished.
///
/// Every input runs on one serial queue in the order the runtime delivered it, so what arrives while the connect runs
/// waits behind it, and reaches the clipboard the connect built.
final class X11ClipboardOwner: Sendable {
    /// How long the connect waits for the display's answers.
    static let deadline = CoreDuration.seconds(10)

    private static let logger = KernovaLogger(subsystem: "app.kernova.agent", category: "Clipboard")

    private let display: String
    private let stagingRoot: ProcessStagingRoot
    /// Where the folder of the host's files is mounted; nil where no runtime directory says.
    private let folderParent: URL?
    private let connectionLost: @MainActor @Sendable () -> Void
    private let folderLost: @Sendable () -> Void
    private let queue = DispatchQueue(label: "app.kernova.agent.clipboard")
    private let inbox = MainActorInbox()
    private let state: Locked<State>

    private struct State: Sendable {
        var clipboard: Clipboard
        /// The host's latest policy, for the owner the connect builds.
        var policy: PolicySnapshot?
        /// Whether the session owns the console, likewise.
        var onConsole = false
    }

    private enum Clipboard: Sendable {
        /// CLIPBOARD has not been usable: the one connect, not yet run.
        case unopened(@Sendable () -> Result<X11Connection, X11ConnectFailure>)
        /// The display's clipboard, the session peer's over it, that one's owner, and the folder of the host's files.
        case live(X11SelectionClipboard, SessionPeerClipboard, ItemFeatureOwner<Void>, ClipboardFolder?)
        /// The connect failed.
        case failed
    }

    /// The owner of the clipboard of `display`, a `DISPLAY` value, presenting the cookie the authority file at
    /// `authority` holds for it, landing the host's representations under `stagingRoot`, and pasting its files from a
    /// folder mounted under `folderParent`. `connectionLost` hears once that a connection it made ended, unless
    /// ``close(then:)`` ended it, and `folderLost` that the folder's mount did.
    init(
        display: String, authority: String, stagingRoot: ProcessStagingRoot, folderParent: URL?,
        connectionLost: @escaping @MainActor @Sendable () -> Void, folderLost: @escaping @Sendable () -> Void
    ) {
        self.display = display
        self.stagingRoot = stagingRoot
        self.folderParent = folderParent
        self.connectionLost = connectionLost
        self.folderLost = folderLost
        state = Locked(
            State(
                clipboard: .unopened {
                    do throws(X11ConnectFailure) {
                        return .success(
                            try X11Connection(display: display, authority: authority, deadline: Self.deadline))
                    } catch {
                        return .failure(error)
                    }
                }))
    }

    /// CLIPBOARD's owner on the session peer's connection, calling into it and reporting through `calls`.
    func owner(calls: PeerItemCalls) -> ItemFeatureOwner<Void> {
        ItemFeatureOwner(
            usable: { [self] usable in queue.async { [self] in self.usable(usable != nil, calls: calls) } },
            events: { [self] _, event in queue.async { [self] in self.event(event) } },
            content: { [self] id, request, representation in
                guard case .live(_, _, let owner, _) = state.withLock({ $0.clipboard }) else {
                    return .failure(WireError(.itemRepresentationUnavailable, debugDetail: "no clipboard offered it"))
                }
                return owner.content(id, request, representation)
            },
            policy: { [self] policy in queue.async { [self] in self.policy(policy) } })
    }

    /// Whether the session owns the console now: only then does this side offer.
    func consoleChanged(_ onConsole: Bool) {
        queue.async { [self] in
            let live = state.withLock { state -> SessionPeerClipboard? in
                state.onConsole = onConsole
                guard case .live(_, let peer, _, _) = state.clipboard else { return nil }
                return peer
            }
            if let live { inbox.send { live.setOnConsole(onConsole) } }
        }
    }

    /// For a process ending: gives the display's CLIPBOARD up and closes the connection, once an input before it is
    /// done, then unmounts the folder, then removes what the clipboard staged, whose files nothing outside the process
    /// names once the folder is gone, and calls `completion`; at once with no connection, which staged nothing.
    func close(then completion: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            guard case .live(let clipboard, _, _, let folder) = state.withLock({ $0.clipboard }) else {
                return completion()
            }
            Task { @MainActor in
                await clipboard.close()
                let finish: @Sendable () -> Void = { [self] in
                    queue.async { [self] in
                        stagingRoot.remove()
                        completion()
                    }
                }
                guard let folder else { return finish() }
                folder.close(then: finish)
            }
        }
    }

    // MARK: The inputs, on the queue

    private func usable(_ usable: Bool, calls: PeerItemCalls) {
        switch state.withLock({ $0.clipboard }) {
        case .live(_, _, let owner, _): owner.usable(usable ? () : nil)
        case .unopened(let open) where usable: connect(open, calls: calls)
        case .unopened, .failed: break
        }
    }

    private func event(_ event: ItemTransferEvent) {
        switch state.withLock({ $0.clipboard }) {
        case .live(_, _, let owner, _): owner.events((), event)
        // An event of CLIPBOARD follows its first usable.
        case .unopened: assertionFailure("a CLIPBOARD event before CLIPBOARD was usable: \(event)")
        // Sent before the host read the absence, which ended its stream.
        case .failed: break
        }
    }

    private func policy(_ policy: PolicySnapshot) {
        let live = state.withLock { state -> ItemFeatureOwner<Void>? in
            state.policy = policy
            guard case .live(_, _, let owner, _) = state.clipboard else { return nil }
            return owner
        }
        live?.policy(policy)
    }

    /// Runs the one connect: on success builds the clipboard over it before the queue runs any later input, and on
    /// failure advertises CLIPBOARD absent.
    private func connect(_ open: () -> Result<X11Connection, X11ConnectFailure>, calls: PeerItemCalls) {
        Self.logger.log(.notice, "Clipboard sharing is on: connecting to X11 display \(display, privacy: .public)")
        let started = DispatchTime.now()
        switch open() {
        case .failure(let failure):
            state.withLock { $0.clipboard = .failed }
            let reason = String(describing: failure)
            Self.logger.log(
                .notice,
                "Clipboard sharing is unavailable: connecting to X11 display \(display, privacy: .public) failed: \(reason, privacy: .public)"
            )
            calls.report(
                .absent(.missingOsComponent, debugDetail: "the X11 connection failed: \(reason)"), of: .clipboard)
        case .success(let connection):
            let milliseconds = (DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
            Self.logger.log(
                .notice, "Connected to X11 display \(display, privacy: .public) in \(milliseconds, privacy: .public) ms"
            )
            let folder = mountFolder()
            if case .failure(let absence) = folder {
                calls.report(.available(ClipboardOffer(filesAbsence: absence).params), of: .clipboard)
            }
            // The build runs on the main actor, which never waits on this queue; until it has run, no later input does.
            queue.suspend()
            inbox.send { [self] in
                build(over: connection, folder: folder, calls: calls)
                queue.resume()
            }
        }
    }

    /// The folder the host's files are pasted from, mounted under ``folderParent``, or why there is none, logged.
    private func mountFolder() -> Result<ClipboardFolder, ClipboardFilesAbsence> {
        guard let folderParent else {
            Self.logger.log(.notice, "Files copied on the host can't be pasted: XDG_RUNTIME_DIR is not set")
            return .failure(.mountFailed)
        }
        do throws(FUSEMountFailure) {
            return .success(try ClipboardFolder.mount(under: folderParent, ended: folderLost))
        } catch {
            Self.logger.log(
                .notice,
                "Files copied on the host can't be pasted: the clipboard folder was not mounted: \(error.detail, privacy: .public)"
            )
            return .failure(error.cause == .helperMissing ? .fuseMissing : .mountFailed)
        }
    }

    /// The clipboard over `connection`, its files pasted from `folder`, or not for the absence it holds, handed the
    /// policy and console state the queue holds, then the link.
    @MainActor
    private func build(
        over connection: X11Connection, folder: Result<ClipboardFolder, ClipboardFilesAbsence>, calls: PeerItemCalls
    ) {
        let files: ClipboardFiles =
            switch folder {
            case .success(let folder): .folder(folder)
            case .failure(let absence): .absent(absence)
            }
        let clipboard = X11SelectionClipboard(
            connection: connection, stagingRoot: stagingRoot, files: files, connectionLost: connectionLost)
        let peer = SessionPeerClipboard(clipboard: clipboard, stagingRoot: stagingRoot, logger: Self.logger)
        let owner = peer.owner(calls: calls)
        let (policy, onConsole) = state.withLock { state in
            state.clipboard = .live(clipboard, peer, owner, try? folder.get())
            return (state.policy, state.onConsole)
        }
        peer.setOnConsole(onConsole)
        if let policy { owner.policy(policy) }
        owner.usable(())
    }
}
#endif
