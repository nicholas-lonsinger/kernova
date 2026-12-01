import Foundation
import KernovaCommandModel

/// Whether the guest agent is installed and current relative to what the host
/// bundles, and whether it's actively responding.
package enum AgentStatus: Equatable, Sendable {
    /// No agent has connected yet — the agent may not be installed, or the VM
    /// may still be booting.
    case waiting

    /// No agent is connected while the session waits for one it expects
    /// (``MissingAgentRule``), within the grace that ends the wait; `expected`
    /// is the version it last reported.
    ///
    /// Resolves once an agent connects, or to `.expectedMissing` when the
    /// agent absence watchdog warns. Synthesized only by
    /// ``synthesize(upstream:missing:awaited:departed:)``.
    case connecting(expected: String)

    /// An agent has been seen on this VM, and the agent this status names
    /// stands as the ``AgentLineStatus`` says.
    case agent(AgentLineStatus)

    package var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }

    /// Resolves the status of the connected agents, `upstream`, with what the
    /// session knows of the absent ones, each named by the version last seen:
    /// a scope the watchdog warned about (`missing`), one it waits for
    /// (`awaited`), and the agent that left most recently (`departed`).
    ///
    /// Called only inside a session. Precedence: `.expectedMissing` beats
    /// `upstream` unless it is `.waiting`, which becomes `.connecting` while a
    /// scope is awaited, else `.disconnected` once an agent has left. Each
    /// synthesized case requires a non-empty version, which the UI renders
    /// beside it; with an empty one the next rule wins.
    static func synthesize(
        upstream: AgentStatus, missing: String?, awaited: String?, departed: String?
    ) -> AgentStatus {
        if let missing, !missing.isEmpty { return .agent(.expectedMissing(expected: missing)) }
        guard case .waiting = upstream else { return upstream }
        if let awaited, !awaited.isEmpty { return .connecting(expected: awaited) }
        if let departed, !departed.isEmpty { return .agent(.disconnected(last: departed)) }
        return upstream
    }

    /// This status without the versions it carries, as every automation
    /// surface names it.
    package var kind: VMAgentStatus {
        switch self {
        case .waiting: .waiting
        case .connecting: .connecting
        case .agent(let status): .agent(status.kind)
        }
    }
}

/// How one guest agent that has been seen stands, with the versions the UI
/// renders beside it — or, as ``AgentStatus/agent(_:)``, the agent a VM's
/// status names.
package enum AgentLineStatus: Equatable, Sendable {
    /// The guest agent is connected and runs the payload the host bundles.
    case current(version: String)

    /// The guest agent is connected, and the host bundles nothing to judge its
    /// version against.
    case connected(version: String)

    /// The guest agent is connected but runs a payload other than the one the
    /// host bundles, and is not updating itself to it.
    case outdated(installed: String, bundled: String)

    /// The guest agent is connected, runs a payload other than the one the host
    /// bundles, and can't take it in place for `reason`: only a reinstall from
    /// the installer disk puts the bundled agent in.
    case reinstallNeeded(installed: String, bundled: String, reason: ReinstallReason)

    /// The guest agent is connected, runs a payload other than the one the host
    /// bundles, and is updating itself to it in-band.
    case updating(installed: String, bundled: String)

    /// The guest agent is connected but the hub judges it unresponsive.
    case unresponsive(version: String)

    /// The host has seen the agent connect on this VM before
    /// (`VMConfiguration.lastSeenAgentVersion` is set), but a grace period
    /// elapsed with none connected — after the VM started or resumed, or after
    /// the agent went away mid-session (``MissingAgentRule``).
    ///
    /// For a VM, synthesized only by
    /// ``AgentStatus/synthesize(upstream:missing:awaited:departed:)``.
    case expectedMissing(expected: String)

    /// The agent connected this session and left with nothing announced — as
    /// the host sees every logout, crash, uninstall and shutdown alike — at
    /// the version `last` it reported; for a VM, with no agent connected and
    /// none awaited.
    ///
    /// Resolves once an agent connects. For a VM, synthesized only by
    /// ``AgentStatus/synthesize(upstream:missing:awaited:departed:)``.
    case disconnected(last: String)

    /// Why an agent can't take the bundled payload in place.
    package enum ReinstallReason: Equatable, Sendable {
        /// It refused the payload because the bundled agent's signature fails
        /// its own launch requirement.
        case launchRefused
        /// The payload this host bundles was signed with no team, so the host
        /// offers it to no agent in place.
        case notTeamSigned
    }

    /// This status without the versions it carries, as every automation
    /// surface names it.
    package var kind: VMAgentLineStatus {
        switch self {
        case .current: .current
        case .connected: .connected
        case .outdated: .outdated
        case .reinstallNeeded: .reinstallNeeded
        case .updating: .updating
        case .unresponsive: .unresponsive
        case .expectedMissing: .expectedMissing
        case .disconnected: .disconnected
        }
    }
}
