import Foundation
import KernovaCommandModel

/// How a VM session's guest agents stand as the host holds them now: whether
/// one is connected or has left, how it compares with what the host bundles,
/// and whether it answers.
package enum AgentStatus: Equatable, Sendable {
    /// No agent is connected, and none has left this session — none may be
    /// set up, or the guest may still be starting.
    case waiting

    /// An agent has connected this session, and the agent this status names
    /// stands as the ``AgentLineStatus`` says.
    case agent(AgentLineStatus)

    /// This status without the versions it carries, as every automation
    /// surface names it.
    package var kind: VMAgentStatus {
        switch self {
        case .waiting: .waiting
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

    /// The agent connected this session and left — as the host sees every
    /// logout, crash, uninstall, shutdown and update relaunch alike — at the
    /// version `last` it reported; for a VM, the agent that left most
    /// recently, with none connected.
    ///
    /// Resolves once an agent connects.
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
        case .disconnected: .disconnected
        }
    }
}
