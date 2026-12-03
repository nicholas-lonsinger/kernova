import Foundation
import KernovaCommandModel

extension VMInstance {
    /// The coarse state this VM is in, as this copy sees it: its reported
    /// status's ``VMStatus/group``.
    var stateBucket: VMStateBucket {
        VMStateReport.status(of: lifecycle, heldByAnotherCopy: heldByAnotherCopy).status.group
    }

    /// What a ``VMLibraryFilter`` reads of this VM, with `networks` the
    /// library's named networks and `tags` its tags.
    func filterSubject(
        bundledPayloadHashes: [VMGuestOS: Data], networks: VMNetworkDirectory.State, tags: [VMTag]
    ) -> VMLibraryFilter.Subject {
        VMLibraryFilter.Subject(
            configuration, lastSeenAgents: GuestAgentScope.allCases.compactMap(lastSeenAgent),
            state: stateBucket, hostState: hostState, hasSnapshots: !snapshotManifest.isEmpty, tags: tags,
            bundledPayloadHashes: bundledPayloadHashes, networks: networks)
    }
}

extension VMArrival {
    /// What a ``VMLibraryFilter`` reads of this arrival: preparing, with no
    /// session, and with the Ephemeral Mode, snapshots and tags of the VM it
    /// becomes as far as ``starting`` knows them; `networks` is the library's
    /// named networks and `tags` its tags.
    func filterSubject(
        bundledPayloadHashes: [VMGuestOS: Data], networks: VMNetworkDirectory.State, tags: [VMTag]
    ) -> VMLibraryFilter.Subject {
        VMLibraryFilter.Subject(
            configuration, lastSeenAgents: GuestAgentScope.allCases.compactMap(configuration.lastSeenAgent),
            state: .preparing, hostState: starting.hostState, hasSnapshots: starting.hasSnapshots, tags: tags,
            bundledPayloadHashes: bundledPayloadHashes, networks: networks)
    }
}

extension LibraryEntry {
    /// What a ``VMLibraryFilter`` reads of this entry, with `networks` the
    /// library's named networks and `tags` its tags; `nil` for a bundle that
    /// is no VM, which holds nothing a filter reads.
    func filterSubject(
        bundledPayloadHashes: [VMGuestOS: Data], networks: VMNetworkDirectory.State, tags: [VMTag]
    ) -> VMLibraryFilter.Subject? {
        switch self {
        case .vm(let instance):
            instance.filterSubject(bundledPayloadHashes: bundledPayloadHashes, networks: networks, tags: tags)
        case .arriving(let arrival):
            arrival.filterSubject(bundledPayloadHashes: bundledPayloadHashes, networks: networks, tags: tags)
        case .unreadable, .pending, .pendingImport: nil
        }
    }
}

extension VMLibraryFilter.Subject {
    /// The subject of a VM configured as `configuration` whose host state is
    /// `hostState`, carrying the tags of `tags` — the library's — it assigns,
    /// and whose agents last reported `lastSeenAgents`, one per scope on
    /// record, judged against `bundledPayloadHashes`.
    fileprivate init(
        _ configuration: VMConfiguration, lastSeenAgents: [GuestAgentSighting], state: VMStateBucket,
        hostState: VMHostState, hasSnapshots: Bool, tags: [VMTag], bundledPayloadHashes: [VMGuestOS: Data],
        networks: VMNetworkDirectory.State
    ) {
        self.init(
            guestOS: configuration.guestOS, state: state,
            network: VMLibraryFilter.Network(NetworkModeChoice(configuration)) { kind, id in
                // While the list can't be read, no named network is known to
                // be one the library does not list.
                networks.listed?.contains { $0.id == id && $0.kind == kind } ?? true
            },
            guestAgent: VMGuestAgentBucket(
                lastSeen: lastSeenAgents.map(\.payloadHash), bundled: bundledPayloadHashes[configuration.guestOS]),
            isEphemeral: hostState.ephemeralModeEnabled, hasSnapshots: hasSnapshots,
            tags: Set(tags.assigned(hostState.tags).map(\.id)))
    }
}
