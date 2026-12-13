import Foundation
import KernovaAgentCore
import KernovaAgentHost
import KernovaCommandModel

/// When a guest agent starts, which is also which agent it is.
package enum GuestAgentScope: String, Codable, Sendable, Hashable, CaseIterable {
    /// At a user's login: a session agent.
    case login
    /// At boot: the system service.
    case system
}

extension VMGuestOS {
    /// The scopes every install of this guest OS's agent connects: a macOS
    /// install, just for the user or for everyone, starts a session agent for
    /// the user at the console; a Linux one is a session agent and a system
    /// service.
    package var installedAgentScopes: Set<GuestAgentScope> {
        switch self {
        case .macOS: [.login]
        case .linux: [.login, .system]
        }
    }
}

extension GuestAgentScope {
    /// The scope `peer` is an agent of.
    package init(of peer: PeerSummary) {
        self = peer.role == .systemPeer ? .system : .login
    }
}

/// What one scope's agent reported on a VM: the version it shows, and the payload it runs, by the SHA-256 the
/// agent hub judges it current by.
package struct GuestAgentSighting: Equatable, Sendable {
    /// The version label it reported.
    package var versionLabel: String
    /// The SHA-256 of the payload it claimed; `nil` for a record kept without one.
    package var payloadHash: Data?

    package init(versionLabel: String, payloadHash: Data?) {
        self.versionLabel = versionLabel
        self.payloadHash = payloadHash
    }

    /// What `peer` reported.
    init(_ peer: PeerSummary) {
        self.init(versionLabel: peer.versionLabel, payloadHash: peer.payloadHash)
    }
}

extension VMConfiguration {
    /// What `scope`'s agent last reported on this VM, as recorded; `nil` when no run recorded one.
    func lastSeenAgent(_ scope: GuestAgentScope) -> GuestAgentSighting? {
        switch scope {
        case .login:
            lastSeenAgentVersion.map { GuestAgentSighting(versionLabel: $0, payloadHash: lastSeenAgentPayloadHash) }
        case .system:
            lastSeenSystemAgentVersion.map {
                GuestAgentSighting(versionLabel: $0, payloadHash: lastSeenSystemAgentPayloadHash)
            }
        }
    }

    /// Records `sighting` as what `scope`'s agent last reported on this VM; `nil` clears the record.
    mutating func recordLastSeenAgent(_ sighting: GuestAgentSighting?, _ scope: GuestAgentScope) {
        switch scope {
        case .login:
            lastSeenAgentVersion = sighting?.versionLabel
            lastSeenAgentPayloadHash = sighting?.payloadHash
        case .system:
            lastSeenSystemAgentVersion = sighting?.versionLabel
            lastSeenSystemAgentPayloadHash = sighting?.payloadHash
        }
    }
}
