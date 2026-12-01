import Foundation

/// What the guest's IPv4 address resolves to for the mode it is on — the one
/// answer every description of a VM states, whether it renders prose or
/// reports the bare address. Whether a caller should wait for one is
/// ``GuestAddressReading``'s answer.
///
/// The three non-address cases are distinct answers: no address the app can
/// see, one that belongs to somebody else's DHCP, and a live session's guest
/// the app is watching but has not seen on its network.
public enum GuestIPAddress: Codable, Sendable, Hashable {
    /// Nothing the app can see states the guest's address — the row is absent
    /// rather than empty.
    case unavailable
    /// Bridged: the guest asks the network, so there is nothing deterministic.
    case externallyAssigned
    /// A session of the guest is live on an app-managed network, and the host
    /// has not seen it use an address there.
    case notObserved
    /// The address the host last saw the guest use on its network.
    case observed(String)

    /// The address itself, `nil` unless one was observed — what a surface
    /// answering with data alone reports, where the other cases are prose.
    public var address: String? {
        guard case .observed(let address) = self else { return nil }
        return address
    }

    private enum CodingKeys: String, CodingKey {
        case state, address
    }

    private enum State: String, Codable {
        case unavailable, externallyAssigned, notObserved, observed
    }

    private var state: State {
        switch self {
        case .unavailable: .unavailable
        case .externallyAssigned: .externallyAssigned
        case .notObserved: .notObserved
        case .observed: .observed
        }
    }

    /// Reads the shape ``encode(to:)`` writes.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(State.self, forKey: .state) {
        case .unavailable: self = .unavailable
        case .externallyAssigned: self = .externallyAssigned
        case .notObserved: self = .notObserved
        case .observed: self = .observed(try container.decode(String.self, forKey: .address))
        }
    }

    /// Writes the case as `state`, beside the `address` only an observed one
    /// carries — the object `--format json` prints.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(address, forKey: .address)
    }
}

/// How a VM's guest address stands now: the address Kernova has seen the guest
/// use, or why there is none — what `kernova ip` prints or refuses with, and
/// what an address wait ends on or waits through.
public enum GuestAddressReading: Codable, Sendable, Hashable {
    /// The address the host last saw the guest use on its network.
    case observed(String)
    /// Kernova can see one, and has not yet: the VM is running, or an
    /// operation holds it.
    case notSeen
    /// The VM is at rest with no operation holding it, so it has no guest to
    /// see.
    case notRunning
    /// Kernova can see no address for the guest as the VM is configured.
    case unobservable(UnobservableGuestAddress)

    /// The address itself, `nil` unless one was observed.
    public var address: String? {
        guard case .observed(let address) = self else { return nil }
        return address
    }

    /// Why Kernova states no address for the guest of the VM named `vm`, `nil`
    /// for an observed one.
    public func refusal(vm: String) -> String? {
        switch self {
        case .observed: nil
        case .notSeen: "Kernova has not seen \u{201C}\(vm)\u{201D} on its network."
        case .notRunning: WaitEnding.notRunning.message(vm: vm, condition: .address)
        case .unobservable(let reason): reason.sentence(vm: vm)
        }
    }
}

/// Why Kernova can see no address for a VM's guest as the VM is configured, so
/// only a change to that configuration could give it one.
public enum UnobservableGuestAddress: String, Codable, Sendable, Hashable {
    /// The network the guest joins assigns its address.
    case bridged
    /// No network, one Kernova cannot see addresses on, or a build that cannot
    /// read the host's ARP table.
    case notObservable

    /// Why Kernova can see no address for the guest of the VM named `vm`.
    public func sentence(vm: String) -> String {
        let vm = "\u{201C}\(vm)\u{201D}"
        return switch self {
        case .bridged: "\(vm) is bridged, so your network assigns its address and Kernova cannot state it."
        case .notObservable: "Kernova has no address for \(vm)."
        }
    }
}
