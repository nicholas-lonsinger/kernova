import Foundation
import KernovaCommandModel
import KernovaKit
import KernovaLogging
import KernovaTransferProgress

/// The IPv4 address the host's ARP table binds each live session's guest to
/// on its app-managed network, by the VM's MAC address — the one answer the
/// Overview, the Network panel and the command surface all state.
///
/// An entry counts for a session while it is unexpired — the table keeps
/// listing an entry for minutes past its expiry
/// (docs/research/2026-09-22-host-arp-table-observes-vmnet-guests.md) — once
/// the host has heard from its neighbor since the session began. The entry
/// outlives the session that refreshed it: a guest leaving the bridge flushes
/// only the bridge's forwarding table (XNU `bridge_delete_member`), so while
/// the bridge stays up — another guest still on the network, or the network's
/// run not yet stopped — the previous session's entry is still there, and only
/// when the host last heard from it sets it apart.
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
    ///
    /// An address a read counted for a session keeps counting while its entry
    /// stays unexpired, heard since or not: an entry heard just after the
    /// session began can date to either side of it from one read to the next
    /// (``ARPReadTime/lastHeard(expiry:)``).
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
    /// seen, rather than none, while a guest of it is live or being brought up
    /// (``VMLifecyclePhase/hasGuestLiveOrComing``).
    func address(for instance: VMInstance) -> GuestIPAddress {
        let phase = instance.phase
        guard phase.hasGuestLiveOrComing, let key = key(for: instance) else {
            return Self.address(withNoGuestLiveOrComing: instance.configuration)
        }
        guard let session = phase.sessionID else { return .notObserved }
        return sightings[Watch(session: session, key: key)].map(GuestIPAddress.observed) ?? .notObserved
    }

    /// What a guest configured as `config` answers for an address while none
    /// of it is live or being brought up — a VM at rest, or one still being
    /// written.
    static func address(withNoGuestLiveOrComing config: VMConfiguration) -> GuestIPAddress {
        // Answered before the capability: external DHCP owns a bridged guest's
        // address whether or not this process can read the table.
        config.joinedNetwork == .bridged ? .externallyAssigned : .unavailable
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
    /// sessions live as the read begins, each with when it began.
    private func read(for watches: [Watch: SuspendingClock.Instant]) async {
        var subnets: [VmnetNetworkID: IPv4Subnet] = [:]
        for network in Set(watches.keys.map(\.key.network)) {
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
        let now = Int(Date().timeIntervalSince1970)
        var seen: [Watch: String] = [:]
        for (watch, began) in watches {
            guard let subnet = subnets[watch.key.network] else { continue }
            seen[watch] = Self.address(
                in: entries, for: watch.key, on: subnet, at: now, heardSince: began, counted: sightings[watch])
        }
        if seen != sightings { sightings = seen }
    }

    // A nonisolated async method runs off the caller's actor, so the sysctl
    // never lands on the main thread.
    nonisolated private static func entries(from reader: any ARPTableReading) async throws -> [ARPEntry] {
        try reader.entries()
    }

    /// The address the guest of a session that began at `began` is bound to
    /// in `entries` under `key`: of the entries carrying its MAC inside
    /// `subnet` and expiring after `now`, heard since `began` or binding the
    /// address the session's last read `counted`, the one expiring last.
    ///
    /// One MAC address on two networks holds a lease on each
    /// (docs/research/2026-09-30-separate-vmnet-networks-isolate-their-guests.md),
    /// so it resolves per network.
    nonisolated static func address(
        in entries: [ARPEntry], for key: Key, on subnet: IPv4Subnet, at now: Int,
        heardSince began: SuspendingClock.Instant, counted: String?
    ) -> String? {
        var latest: (address: String, expiry: Int)?
        for entry in entries
        where entry.hardwareAddress == key.hardwareAddress && entry.expiry > now && subnet.contains(entry.ipv4) {
            let address = IPv4Value.string(entry.ipv4)
            guard entry.lastHeard > began || address == counted, (latest?.expiry ?? .min) < entry.expiry
            else { continue }
            latest = (address, entry.expiry)
        }
        return latest?.address
    }

    /// Every live session this observer answers for, with when it began.
    private func watches() -> [Watch: SuspendingClock.Instant] {
        guard let roster else { return [:] }
        var watches: [Watch: SuspendingClock.Instant] = [:]
        for instance in roster.instances {
            guard let session = instance.phase.sessionID, let began = instance.activity.sessionBegan,
                let key = key(for: instance)
            else { continue }
            watches[Watch(session: session, key: key)] = began
        }
        return watches
    }

    /// What a live `instance` is watched under, `nil` where nothing here can
    /// see its address: a process that cannot read the table, a network this
    /// build realizes other than as an app-managed vmnet network (none,
    /// Bridged, system NAT), or a MAC address that does not parse.
    ///
    /// The network is the app-managed one the live device is attached to —
    /// for a Bridged VM on its own NAT network, that one — and otherwise the
    /// one the configuration joins.
    private func key(for instance: VMInstance) -> Key? {
        let config = instance.configuration
        guard entitlements.supportsGuestAddressObservation,
            let mac = config.macAddress, let hardwareAddress = EthernetAddress(mac)
        else { return nil }
        if case .attached(.vmnet(let selection))? = instance.networkAttachment {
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
