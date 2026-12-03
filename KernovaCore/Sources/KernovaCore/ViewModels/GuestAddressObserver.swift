import Foundation
import KernovaCommandModel
import KernovaKit
import KernovaLogging
import KernovaTransferProgress

/// The IPv4 address the host's ARP table binds each live session's guest to
/// on its app-managed network, by the VM's MAC address — the one answer the
/// Overview, the Network panel and the command surface all state.
///
/// An entry counts only while it is unexpired: the table keeps listing an entry
/// for minutes past its expiry
/// (docs/research/2026-09-22-host-arp-table-observes-vmnet-guests.md).
///
/// The table is read every ``pollInterval`` seconds, off the main actor,
/// while at least one VM is running on an app-managed network, and not at all
/// otherwise.
@MainActor
@Observable
final class GuestAddressObserver {
    nonisolated private static let logger = KernovaLogger(
        subsystem: "app.kernova", category: "GuestAddressObserver")

    /// How often, in seconds, the table is read while anything is watched.
    nonisolated static let pollInterval: TimeInterval = 2

    /// A VM's MAC address on the network it joins.
    struct Key: Hashable, Sendable {
        let hardwareAddress: EthernetAddress
        let network: VmnetNetworkID
    }

    /// A live session's guest, under the key its VM is watched by.
    struct Watch: Hashable, Sendable {
        let session: UUID
        let key: Key
    }

    /// The address the last read saw each session's guest use, for the
    /// sessions live when that read began.
    private var sightings: [Watch: String] = [:]

    @ObservationIgnored private let reader: any ARPTableReading
    @ObservationIgnored private let vmnetNetworks: VmnetNetworkService
    /// What this build authorizes: whether the table can be read at all, and
    /// which networks an app-managed vmnet network realizes.
    @ObservationIgnored private let entitlements: EntitlementService
    @ObservationIgnored private let clock: any EngineClock

    /// Which VMs exist. Weak and assigned after construction: the library owns
    /// this observer, so a strong reference back would be a cycle.
    @ObservationIgnored weak var roster: (any VMInstanceRoster)?

    @ObservationIgnored private var readTask: Task<Void, Never>?
    /// Whether the last read failed, so a failing streak is logged once.
    @ObservationIgnored private var readIsFailing = false

    init(
        reader: any ARPTableReading,
        vmnetNetworks: VmnetNetworkService,
        entitlements: EntitlementService,
        clock: any EngineClock = makePlatformEngineClock()
    ) {
        self.reader = reader
        self.vmnetNetworks = vmnetNetworks
        self.entitlements = entitlements
        self.clock = clock
    }

    /// What `instance`'s guest is seen using for an address on the network it
    /// joins: what a read begun during its live session found, and not yet
    /// seen, rather than none, while that session is live and watched.
    ///
    /// The entry a read finds is the host's, which no session owns: a guest
    /// leaving the bridge flushes only the bridge's forwarding table (XNU
    /// `bridge_delete_member`), so while the bridge stays up — another guest
    /// still on the network, or the network's run not yet stopped — the entry
    /// the previous session's guest refreshed is still there, and nothing the
    /// table reports tells the two guests apart.
    func address(for instance: VMInstance) -> GuestIPAddress {
        guard let watch = watch(of: instance) else { return Self.unwatchedAddress(of: instance.configuration) }
        return sightings[watch].map(GuestIPAddress.observed) ?? .notObserved
    }

    /// How `instance`'s guest address stands: the address ``address(for:)``
    /// observed, else why there is none — Kernova can see none as the VM is
    /// configured and attached, the VM is at rest, or not seen yet.
    func reading(for instance: VMInstance) -> GuestAddressReading {
        guard key(for: instance) != nil else { return .unobservable(Self.unobservability(of: instance.configuration)) }
        if let watch = watch(of: instance), let seen = sightings[watch] { return .observed(seen) }
        return instance.isAtRest ? .notRunning : .notSeen
    }

    /// ``reading(for:)`` for a VM configured as `config` that is still being
    /// written, which runs nothing and is not at rest.
    func reading(arrivingAs config: VMConfiguration) -> GuestAddressReading {
        key(for: config, attachedTo: nil) == nil ? .unobservable(Self.unobservability(of: config)) : .notSeen
    }

    /// What a guest configured as `config` answers for an address while no
    /// session of it is watched — a VM with none live, one still being
    /// written, or one whose address nothing here can see.
    static func unwatchedAddress(of config: VMConfiguration) -> GuestIPAddress {
        switch unobservability(of: config) {
        case .bridged: .externallyAssigned
        case .notObservable: .unavailable
        }
    }

    /// Why nothing here states an address for a guest configured as `config`
    /// that is not watched. Bridged comes first: external DHCP owns a bridged
    /// guest's address whether or not this process can read the table.
    private static func unobservability(of config: VMConfiguration) -> UnobservableGuestAddress {
        config.joinedNetwork == .bridged ? .bridged : .notObservable
    }

    /// Starts reading the table if a VM is running on an app-managed network
    /// and no read loop is — called wherever a VM can start being one. The
    /// loop ends by itself at the first pass that finds nothing to watch.
    func watch() {
        guard readTask == nil, !watches().isEmpty else { return }
        readTask = Task { await self.readWhileWatched() }
    }

    private func readWhileWatched() async {
        while !Task.isCancelled {
            let watches = watches()
            guard !watches.isEmpty else { break }
            await read(for: watches)
            do { try await clock.sleep(for: Self.pollInterval) } catch { break }
        }
        readTask = nil
    }

    /// Reads the table once and publishes what it shows for `watches`, the
    /// sessions live as the read begins.
    private func read(for watches: Set<Watch>) async {
        let keys = Set(watches.map(\.key))
        var subnets: [VmnetNetworkID: IPv4Subnet] = [:]
        for network in Set(keys.map(\.network)) {
            subnets[network] = vmnetNetworks.ipv4Subnet(for: network)
        }
        let entries: [ARPEntry]
        do {
            entries = try await Self.entries(from: reader)
            readIsFailing = false
        } catch {
            if !readIsFailing {
                Self.logger.log(
                    .error,
                    "Could not read the host's ARP table — guest addresses read as not seen until a read succeeds: \(error.localizedDescription, privacy: .public)"
                )
            }
            readIsFailing = true
            entries = []
        }
        // The table stamps each expiry in Unix seconds, so it is measured
        // against the calendar rather than the monotonic `clock`.
        let addresses = Self.addresses(
            in: entries, for: keys, on: subnets, at: Int(Date().timeIntervalSince1970))
        var seen: [Watch: String] = [:]
        for watch in watches {
            seen[watch] = addresses[watch.key]
        }
        if seen != sightings { sightings = seen }
    }

    // A nonisolated async method runs off the caller's actor, so the sysctl
    // never lands on the main thread.
    nonisolated private static func entries(from reader: any ARPTableReading) async throws -> [ARPEntry] {
        try reader.entries()
    }

    /// The address each of `keys` is bound to in `entries`: of the entries
    /// carrying its MAC inside its network's subnet and expiring after `now`,
    /// the one expiring last. A permanent entry (expiry `0`) never counts — the
    /// host's own addresses and multicast groups are the ones the table holds.
    ///
    /// One MAC address on two networks holds a lease on each
    /// (docs/research/2026-09-30-separate-vmnet-networks-isolate-their-guests.md),
    /// so it resolves per network.
    nonisolated static func addresses(
        in entries: [ARPEntry], for keys: Set<Key>, on subnets: [VmnetNetworkID: IPv4Subnet],
        at now: Int
    ) -> [Key: String] {
        var latest: [Key: ARPEntry] = [:]
        for entry in entries where entry.expiry > now {
            for (network, subnet) in subnets where subnet.contains(entry.ipv4) {
                let key = Key(hardwareAddress: entry.hardwareAddress, network: network)
                guard keys.contains(key), (latest[key]?.expiry ?? .min) < entry.expiry else { continue }
                latest[key] = entry
            }
        }
        return latest.mapValues { IPv4Value.string($0.ipv4) }
    }

    /// Every live session this observer answers for.
    private func watches() -> Set<Watch> {
        guard let roster else { return [] }
        return Set(roster.instances.compactMap(watch(of:)))
    }

    /// What `instance`'s live session is watched under, `nil` with no session
    /// live or nothing here that can see its address.
    private func watch(of instance: VMInstance) -> Watch? {
        guard let session = instance.lifecycle.sessionID, let key = key(for: instance) else { return nil }
        return Watch(session: session, key: key)
    }

    /// What a live `instance` is watched under, `nil` where nothing here can
    /// see its address.
    private func key(for instance: VMInstance) -> Key? {
        key(for: instance.configuration, attachedTo: instance.networkAttachment)
    }

    /// What a guest configured as `config`, its network device reporting
    /// `attachment`, is watched under, `nil` where nothing here can see its
    /// address: a process that cannot read the table, a network this build
    /// realizes other than as an app-managed vmnet network (none, Bridged,
    /// system NAT), or a MAC address that does not parse.
    ///
    /// The network is the app-managed one the live device is attached to —
    /// for a Bridged VM on its own NAT network, that one — and otherwise the
    /// one the configuration joins.
    private func key(for config: VMConfiguration, attachedTo attachment: NetworkAttachmentState?) -> Key? {
        guard entitlements.supportsGuestAddressObservation,
            let mac = config.macAddress, let hardwareAddress = EthernetAddress(mac)
        else { return nil }
        if case .attached(.vmnet(let selection))? = attachment {
            return Key(hardwareAddress: hardwareAddress, network: selection.network(of: config.id))
        }
        guard let joined = config.joinedNetwork, case .vmnet(let network) = joined,
            case .vmnet? = entitlements.realization(of: joined)
        else { return nil }
        return Key(hardwareAddress: hardwareAddress, network: network)
    }

    #if DEBUG
    /// Reads the table once now, outside the loop, for tests that assert on an
    /// answer rather than on the cadence.
    func readForTesting() async {
        await read(for: watches())
    }
    #endif
}
