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
import KernovaLogging
import KernovaPlatformPOSIX

/// The user's GNOME desktop's UI scale, set through GSettings' command-line tool.
/// Mutter takes a new value up at its next display reconfiguration (observed on GNOME 50.1 and 51.2, 2026-12-22).
struct GNOMEDisplayScale: Sendable {
    private static let logger = KernovaLogger(subsystem: "app.kernova.agent", category: "DisplayScale")
    /// Where each scale is set, one at a time in the order they came.
    private static let queue = DispatchQueue(label: "app.kernova.agent.display-scale")

    /// The absolute path of `gsettings`.
    let gsettings: String

    /// What the peer of `role` serves of DISPLAY_SCALE in `environment`: the session peer of a GNOME desktop with
    /// `gsettings` on its `PATH` serves it, and one record says why a session peer does not.
    static func support(role: PeerRole, environment: [String: String]) -> DisplayScaleSupport {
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
        let display = GNOMEDisplayScale(gsettings: gsettings)
        return .served(apply: { scale in display.apply(scale) })
    }

    /// Sets the desktop's scaling factor to `scale`, without waiting for it.
    func apply(_ scale: UInt32) {
        Self.queue.async { set(scale) }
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
