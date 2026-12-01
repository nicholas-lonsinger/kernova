/// A peer's connection to the host as its UI shows it, folded from the connection's events.
public enum HostConnectionState: Sendable, Equatable {
    /// No connection: the peer is dialing, or waiting to.
    case connecting
    /// The host's Hello was read, and the connection has not closed since.
    case connected

    /// The state after `event`; an event that says nothing about the connection leaves it unchanged.
    public func after(_ event: PeerEvent) -> HostConnectionState {
        switch event {
        case .role(.established): .connected
        case .closed: .connecting
        case .role(.policyReceived), .role(.updateAvailable), .role(.itemFeatureUsable), .items, .dragTake, .itemReply,
            .diagnostic:
            self
        }
    }
}
