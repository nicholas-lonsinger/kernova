import Foundation
import KernovaAgentCore
import KernovaAgentHost
import KernovaCommandModel
import KernovaWire

/// What every surface shows of a VM's Kernova guest agents, as the agent hub
/// reports them: one status, which the icons, status lines and automation
/// read, then each agent and each capability.
package struct GuestAgentPresentation: Equatable, Sendable {
    /// The agents' state as one value.
    package var status: AgentStatus
    /// One line per agent: the connected ones newest first, then the ones that
    /// left this session, most recently gone first.
    package var agents: [AgentLine]
    /// One row per capability, in the order shown.
    package var capabilities: [CapabilityRow]

    /// One agent, which the status window and `kernova info` both show.
    package struct AgentLine: Equatable, Sendable {
        /// Where the agent is, and how it stands while connected.
        package enum Standing: Equatable, Sendable {
            /// Connected: how it compares with the agent Kernova bundles.
            case connected(PeerSummary.Standing)
            /// Left this session, and no agent of its identity has connected
            /// since.
            case disconnected
        }

        package var role: VMAgentRole
        /// The user a session agent runs for; `nil` for the system agent or one
        /// that names none.
        package var user: String?
        /// The version it reports — for one that left, the one it reported
        /// last — empty when there is none.
        package var version: String
        package var standing: Standing

        package init(role: VMAgentRole, user: String?, version: String, standing: Standing) {
            self.role = role
            self.user = user
            self.version = version
            self.standing = standing
        }

        /// The line of `peer`, connected or gone as `standing` says.
        init(_ peer: PeerSummary, standing: Standing) {
            let isSystem = peer.role == .systemPeer
            self.init(
                role: isSystem ? .system : .session, user: isSystem || peer.userName.isEmpty ? nil : peer.userName,
                version: peer.versionLabel, standing: standing)
        }

        /// Which agent: ``VMAgentRole/title(user:)``.
        package var title: String { role.title(user: user) }

        /// What the line shows of it: whether it is the agent Kernova bundles,
        /// or only its version where Kernova bundles nothing to compare it
        /// against.
        package var state: String {
            switch standing {
            case .connected(let standing):
                switch standing {
                case .current: return "Up to date"
                case .outdated(_, .updating): return "Updating\u{2026}"
                case .outdated(_, .failed): return "Update failed"
                case .outdated(_, .launchRefused), .outdated(_, .notTeamSigned): return "Can\u{2019}t update in place"
                case .outdated(_, .unavailable): return "Out of date; this agent can\u{2019}t update itself"
                case .notOffered: return version.isEmpty ? "Connected" : "Version \(version)"
                }
            case .disconnected:
                return "Disconnected"
            }
        }

        /// The agent's state alone: for a connected one, what the
        /// presentation's status would be with it the only agent; for one that
        /// left, disconnected at the version it reported last.
        package var status: AgentLineStatus {
            switch standing {
            case .connected(let standing):
                GuestAgentPresentation.status(of: (standing, version), beside: [])
            case .disconnected:
                .disconnected(last: version)
            }
        }
    }

    /// One capability's availability.
    package struct CapabilityRow: Equatable, Sendable {
        /// What it does for the user.
        package var title: String
        /// Whether it is available now.
        package var isAvailable: Bool
        /// What it is doing while available, and why it is not otherwise.
        package var detail: String
    }

    /// The presentation of the agents in `snapshot`, as the host holds them
    /// now: each connected agent with its standing, and each that left this
    /// session disconnected, whatever it was doing as it left. The status is
    /// the connected agents' (``status(of:)``); with none connected, the one
    /// that left most recently, disconnected; and waiting while none has
    /// connected this session. The capabilities are those of a `guestOS` guest.
    package init(hub snapshot: AgentHubSnapshot, guestOS: VMGuestOS) {
        status = Self.status(of: snapshot.peers)
        if status == .waiting, let departed = snapshot.away.first {
            status = .agent(.disconnected(last: departed.versionLabel))
        }
        agents =
            snapshot.peers.map { AgentLine($0, standing: .connected($0.standing)) }
            + snapshot.away.map { AgentLine($0, standing: .disconnected) }
        var capabilities = [
            snapshot.peers.isEmpty
                ? CapabilityRow(title: "Status", isAvailable: false, detail: Self.reason(.noAgent))
                : CapabilityRow(title: "Status", isAvailable: true, detail: "Connected"),
            Self.row("Guest logs in Console", snapshot.features[.logs], availableDetail: "On"),
        ]
        // A macOS guest takes its density from its display device.
        if guestOS == .linux {
            capabilities.append(Self.displayScaleRow(snapshot.features[.displayScale]))
        }
        capabilities += [
            snapshot.inBandUpdatesWithheld
                ? CapabilityRow(
                    title: "Automatic agent updates", isAvailable: false,
                    detail: "Needs a team-signed build of Kernova")
                : Self.row("Automatic agent updates", snapshot.features[.update], availableDetail: "On"),
            Self.powerRow(ignoringApps: false, snapshot),
            Self.powerRow(ignoringApps: true, snapshot),
        ]
        self.capabilities = capabilities
    }

    /// The row of the display scale.
    private static func displayScaleRow(_ status: Availability<Data>) -> CapabilityRow {
        let detail =
            switch status {
            case .available: "On"
            case .absent(.missingOsComponent, _): "Needs a GNOME desktop in the guest."
            case .absent(let reason, _): consoleReason(reason)
            }
        let isAvailable = if case .available = status { true } else { false }
        return CapabilityRow(title: "Display scale", isAvailable: isAvailable, detail: detail)
    }

    /// The row of Stop and Restart, or of Stop Anyway and Restart Anyway when
    /// `ignoringApps`: the routing of its kind running now, else the agent
    /// the hub's provision of that kind would ask, else why none would.
    private static func powerRow(ignoringApps: Bool, _ snapshot: AgentHubSnapshot) -> CapabilityRow {
        let title = ignoringApps ? "Stop Anyway and Restart Anyway" : "Stop and Restart"
        if let routing = snapshot.routing, routing.ignoringApps == ignoringApps {
            let detail =
                switch routing.stage {
                case .asking where routing.role == .systemPeer: "Asking the system service\u{2026}"
                case .asking: "Asking the session agent\u{2026}"
                case .accepted: "Shutting down\u{2026}"
                case .askingApps: "Asking apps to quit\u{2026}"
                case .waitingOnApps(let apps):
                    "Waiting on \(ListFormatter.localizedString(byJoining: apps.map(\.displayName)))"
                }
            return CapabilityRow(title: title, isAvailable: true, detail: detail)
        }
        switch ignoringApps ? snapshot.powerIgnoringApps : snapshot.power {
        case .agent(.systemPeer):
            return CapabilityRow(title: title, isAvailable: true, detail: "Through the system service")
        case .agent:
            return CapabilityRow(title: title, isAvailable: true, detail: "Through the session agent")
        case .absent(.notOnConsole):
            return CapabilityRow(title: title, isAvailable: false, detail: atGuestScreen)
        case .absent(.noAgent) where ignoringApps:
            return CapabilityRow(title: title, isAvailable: false, detail: "No system service is connected.")
        case .absent(let reason):
            return CapabilityRow(title: title, isAvailable: false, detail: Self.reason(reason))
        }
    }

    /// The row titled `title` for a feature whose merged status is `status`.
    private static func row(_ title: String, _ status: Availability<Data>, availableDetail: String) -> CapabilityRow {
        switch status {
        case .available: CapabilityRow(title: title, isAvailable: true, detail: availableDetail)
        case .absent(let reason, _): CapabilityRow(title: title, isAvailable: false, detail: Self.reason(reason))
        }
    }

    /// What `reason` means, as the user reads it.
    static func reason(_ reason: AbsenceReason) -> String {
        switch reason {
        case .noAgent: "No Kernova agent is connected."
        case .disabledByPolicy: "Turned off in Settings."
        case .versionMismatch, .protocolMismatch: "The agent is out of date."
        case .notImplemented: "This agent doesn't offer it."
        default: "Unavailable."
        }
    }

    /// What `absence` means, as the user reads it, for a capability only an agent in the session at the guest's
    /// screen serves: where only a system service or another session's agent is connected, it says where the
    /// capability is available instead.
    static func consoleReason(_ absence: AbsenceReason) -> String {
        switch absence {
        case .notOnConsole, .notServedByRole: atGuestScreen
        default: reason(absence)
        }
    }

    private static let atGuestScreen = "Available to the session at the guest\u{2019}s screen."

    /// The agents' state as one value: an agent that can't take the update in
    /// place first, then another outdated agent that is not updating
    /// itself, then one that is, else the newest — current only when every
    /// agent is, and connected when the host bundles nothing to judge any of
    /// them against.
    package static func status(of peers: [PeerSummary]) -> AgentStatus {
        let agents: [Agent] = peers.map { ($0.standing, $0.versionLabel) }
        guard let newest = agents.first else { return .waiting }
        return .agent(status(of: newest, beside: Array(agents.dropFirst())))
    }

    /// One agent, as the status reads it: how it stands, and its version.
    fileprivate typealias Agent = (standing: PeerSummary.Standing, version: String)

    /// How `newest` and the agents `older` than it stand as one, by the
    /// precedence ``status(of:)`` states.
    fileprivate static func status(of newest: Agent, beside older: [Agent]) -> AgentLineStatus {
        var outdated: AgentLineStatus?
        var updating: AgentLineStatus?
        let agents = [newest] + older
        for agent in agents {
            guard case .outdated(let offered, let update) = agent.standing else { continue }
            switch update {
            case .launchRefused:
                return .reinstallNeeded(installed: agent.version, bundled: offered, reason: .launchRefused)
            case .notTeamSigned:
                return .reinstallNeeded(installed: agent.version, bundled: offered, reason: .notTeamSigned)
            case .failed, .unavailable: outdated = outdated ?? .outdated(installed: agent.version, bundled: offered)
            case .updating: updating = updating ?? .updating(installed: agent.version, bundled: offered)
            }
        }
        if let status = outdated ?? updating { return status }
        return agents.allSatisfy { $0.standing == .current }
            ? .current(version: newest.version) : .connected(version: newest.version)
    }
}
