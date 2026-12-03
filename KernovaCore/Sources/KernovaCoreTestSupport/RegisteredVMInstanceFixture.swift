import Foundation
import KernovaAgentHost
import KernovaCommandModel

@testable import KernovaCore

/// Registers a `VMInstance` the way `VMCommandCoreTests` and
/// `VMCapabilityCatalogTests` both need one built.
@MainActor
enum RegisteredVMInstanceFixture {
    /// Wired the way every real construction site is, so the per-instance
    /// hooks a verb answers — the power-off that starts an Ephemeral revert,
    /// above all — are actually connected, and with its bundle in `library`'s
    /// storage.
    ///
    /// `snapshots` seeds the manifest. `mutate` runs after networking is
    /// turned off, so it can turn it back on.
    @discardableResult
    static func register(
        name: String, lifecycle: VMLifecycle, guestOS: VMGuestOS, snapshots: [VMSnapshot] = [],
        library: VMLibrary, preferences: AppPreferences,
        hostState: VMHostState = VMHostState(), agentConnector: (any HostConnectionMaking)? = nil,
        mutate: (inout VMConfiguration) -> Void = { _ in }
    ) -> VMInstance {
        library.registerFixture(
            name: name, guestOS: guestOS, lifecycle: lifecycle, preferences: preferences, hostState: hostState,
            snapshots: VMSnapshotManifest(snapshots: snapshots), agentConnector: agentConnector,
            mutate: {
                $0.networkEnabled = false
                mutate(&$0)
            })
    }
}
