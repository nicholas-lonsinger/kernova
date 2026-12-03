import Foundation

/// How a VM's guest address stands now: the address Kernova has seen the guest
/// use, or why there is none — the one answer every description of a VM
/// states, what `kernova ip` prints or refuses with, and what an address wait
/// ends on or waits through.
public enum GuestAddressReading: Codable, Sendable, Hashable {
    /// The address the host last saw the guest use on its network.
    case observed(String)
    /// A session is in memory, and Kernova has not seen its guest use an
    /// address: not yet, or its network device is on no network.
    case notSeen
    /// No session is in memory, so there is no guest to see.
    case notRunning
    /// Another copy of Kernova holds the VM, so this copy has no session of
    /// it, and no guest of it to see.
    case heldByAnotherCopy
    /// Kernova can see no address for the guest as the VM is configured and
    /// attached.
    case unobservable(UnobservableGuestAddress)

    /// The address itself, `nil` unless one was observed — what a surface
    /// answering with data alone reports, where the other cases are prose.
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
        case .heldByAnotherCopy: CommandErrorDTO.heldByAnotherCopyMessage(vm: vm)
        case .unobservable(let reason): reason.sentence(vm: vm)
        }
    }

    /// The reading as a field of a VM's description states it: the address,
    /// or a label for why there is none — `nil` where nothing is said, as
    /// for a VM with no guest or one whose address nothing here can see.
    public var displayText: String? {
        switch self {
        case .observed(let address): address
        case .notSeen: "Not seen on the network"
        case .unobservable(.bridged): "Assigned by your network"
        case .unobservable(.notObservable), .notRunning, .heldByAnotherCopy: nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case state, address, reason
    }

    private enum State: String, Codable {
        case observed, notSeen, notRunning, heldByAnotherCopy, unobservable
    }

    /// Reads the shape ``encode(to:)`` writes.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(State.self, forKey: .state) {
        case .observed: self = .observed(try container.decode(String.self, forKey: .address))
        case .notSeen: self = .notSeen
        case .notRunning: self = .notRunning
        case .heldByAnotherCopy: self = .heldByAnotherCopy
        case .unobservable:
            self = .unobservable(try container.decode(UnobservableGuestAddress.self, forKey: .reason))
        }
    }

    /// Writes the case as `state`, beside the `address` an observed one
    /// carries or the `reason` an unobservable one does — the object
    /// `--format json` prints.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .observed(let address):
            try container.encode(State.observed, forKey: .state)
            try container.encode(address, forKey: .address)
        case .notSeen:
            try container.encode(State.notSeen, forKey: .state)
        case .notRunning:
            try container.encode(State.notRunning, forKey: .state)
        case .heldByAnotherCopy:
            try container.encode(State.heldByAnotherCopy, forKey: .state)
        case .unobservable(let reason):
            try container.encode(State.unobservable, forKey: .state)
            try container.encode(reason, forKey: .reason)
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
