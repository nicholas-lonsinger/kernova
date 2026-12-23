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

// Apple's Dispatch marks its source protocols `Sendable`; swift-corelibs-libdispatch does not.
@preconcurrency import Dispatch
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaDBus
import KernovaLogging
import KernovaPlatformLinux
import KernovaPlatformPOSIX
import KernovaSynchronization

/// The user's GNOME desktop's UI scale: what is on the display now, asked of Mutter's `DisplayConfig`, and what Mutter
/// gives a display mode it has no configuration for, the `scaling-factor` GSettings key. With the key unset such a mode,
/// a login's first or a resize's, comes up at 1 and is corrected on screen; with only the key, Mutter takes the scale up
/// at its next new mode (docs/research/2026-12-23-mutter-display-scale.md).
final class GNOMEDisplayScale: Sendable {
    private static let logger = KernovaLogger(subsystem: "app.kernova.agent", category: "DisplayScale")

    /// The absolute path of `gsettings`.
    private let gsettings: String
    private let mutter: MutterDisplayConfig
    /// Where each scale is set and each change of Mutter's is answered, one at a time in the order they came.
    private let queue = DispatchQueue(label: "app.kernova.agent.display-scale")
    /// The scale the host last stated, and the asking for it; nil until it states one. Touched only on `queue`.
    private let asked = Locked<(scale: UInt32, attempts: MutterScaleAttempts)?>(nil)

    private init(gsettings: String, mutter: MutterDisplayConfig) {
        self.gsettings = gsettings
        self.mutter = mutter
    }

    /// What the peer of `role` serves of DISPLAY_SCALE in `environment`: the session peer of a GNOME desktop with
    /// `gsettings` on its `PATH` and Mutter's changes to follow on the session bus serves it, and one record says why
    /// a session peer does not. `connectionLost` is called if that bus connection ends.
    static func support(
        role: PeerRole, environment: [String: String], connectionLost: @escaping @Sendable () -> Void
    ) -> DisplayScaleSupport {
        guard role == .sessionPeer else { return .absent(.notServedByRole, debugDetail: "") }
        func unavailable(_ reason: String) -> DisplayScaleSupport {
            logger.log(.notice, "The display's scale is not applied: \(reason, privacy: .public)")
            return .absent(.missingOsComponent, debugDetail: reason)
        }
        guard AgentShell.isGNOME(environment) else {
            return unavailable(
                "XDG_CURRENT_DESKTOP '\(environment["XDG_CURRENT_DESKTOP"] ?? "")' names no GNOME desktop")
        }
        let directories = (environment["PATH"] ?? "").split(separator: ":")
        guard
            let gsettings = directories.lazy.map({ directory -> String in "\(directory)/gsettings" }).first(where: {
                $0.hasPrefix("/") && access($0, X_OK) == 0
            })
        else { return unavailable("no gsettings in PATH") }
        let bus: DBusBusConnection
        do throws(DBusConnectError) {
            bus = try DBusBusConnection(bus: .user) { _ in connectionLost() }
        } catch {
            return unavailable("cannot reach the session bus: \(error)")
        }
        let display = GNOMEDisplayScale(gsettings: gsettings, mutter: MutterDisplayConfig(connection: bus))
        do throws(DBusServiceError) {
            try display.mutter.observeChanges { [weak display] in display?.mutterChanged() }
        } catch {
            return unavailable("cannot follow Mutter's display changes: \(error)")
        }
        return .served(apply: { scale in display.apply(scale) })
    }

    /// Sets the desktop's scale to `scale`, without waiting for it.
    func apply(_ scale: UInt32) {
        queue.async { [self] in
            asked.withLock { $0 = (scale, MutterScaleAttempts(scale: scale)) }
            reconcile()
            set(scale)
        }
    }

    private func mutterChanged() {
        queue.async { [weak self] in self?.reconcile() }
    }

    /// Asks Mutter for the stated scale until the display has it or `MutterScaleAttempts` ends the asking. A state
    /// that cannot be read ends the pass, and Mutter's next change reads again.
    private func reconcile() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let scale = asked.withLock({ $0?.scale }) else { return }
        do throws(DBusServiceError) {
            var current = try mutter.currentState()
            while asked.withLock({ $0?.attempts.shouldApply(to: current.layout) }) == true {
                var failure: DBusServiceError?
                do throws(DBusServiceError) {
                    try mutter.apply(current, scaledBy: scale)
                } catch {
                    failure = error
                }
                let after = try mutter.currentState()
                log(asked: scale, before: current.layout, after: after.layout, failure: failure)
                current = after
            }
        } catch {
            Self.logger.log(
                .notice,
                """
                Cannot read Mutter's display state, so scale \(scale) is not applied: \
                \(String(describing: error), privacy: .public)
                """)
        }
    }

    private func log(
        asked scale: UInt32, before: MutterDisplayState.Layout, after: MutterDisplayState.Layout,
        failure: DBusServiceError?
    ) {
        func other(than scale: UInt32, in layout: MutterDisplayState.Layout) -> String {
            layout.logicalMonitors.first { $0.scale != Double(scale) }.map { String($0.scale) } ?? String(scale)
        }
        guard !after.isScaled(by: scale) else {
            return Self.logger.log(
                .notice,
                "Mutter's display scale is now \(scale); it was \(other(than: scale, in: before), privacy: .public)")
        }
        let said = failure.map { String(describing: $0) } ?? "it reported no error"
        Self.logger.log(
            .notice,
            """
            Mutter left the display at scale \(other(than: scale, in: after), privacy: .public) when asked for \
            \(scale): \(said, privacy: .public)
            """)
    }

    private func set(_ scale: UInt32) {
        var spawn = ProcessSpawn(
            [gsettings, "set", "org.gnome.desktop.interface", "scaling-factor", String(scale)], searchesPath: false)
        spawn.input = .discarded
        spawn.output = .discarded
        spawn.error = .captured
        let child: SpawnedProcess
        do throws(SpawnFailure) {
            child = try spawn.start()
        } catch {
            return Self.logger.log(
                .error, "Cannot set the GNOME scaling factor: gsettings did not start: errno \(error.number)")
        }
        let said = String(decoding: child.readCaptured(limit: 1024), as: UTF8.self)
        let termination = child.wait()
        guard termination == .exited(0) else {
            return Self.logger.log(
                .error,
                """
                Cannot set the GNOME scaling factor: gsettings ended \(String(describing: termination), privacy: .public): \
                \(said, privacy: .public)
                """)
        }
        Self.logger.log(.notice, "Set the GNOME scaling factor to \(scale)")
    }
}
#endif
