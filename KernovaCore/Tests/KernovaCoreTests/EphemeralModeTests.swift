import Foundation
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// What a `VMInstance` reports about its ephemeral baseline.
@Suite("Ephemeral Mode Instance Tests", .serialized, .caseScoped)
@MainActor
struct EphemeralModeInstanceTests {
    private let preferences = makeTestPreferences()

    private func makeInstance(
        lifecycle: VMLifecycle = .stopped, _ hostState: VMHostState = VMHostState()
    ) -> VMInstance {
        VMInstanceFixture.make(
            name: "Throwaway", lifecycle: lifecycle, preferences: preferences, hostState: hostState)
    }

    @Test("A VM with the mode off has no baseline")
    func noBaselineWhileOff() {
        let snapshot = VMSnapshot(name: "Clean", macAddress: nil)
        let instance = makeInstance(VMHostState(ephemeralBaselineSnapshotID: snapshot.id))
        instance.seedSnapshotManifest(VMSnapshotManifest(snapshots: [snapshot], currentID: snapshot.id))

        #expect(instance.ephemeralBaselineSnapshot == nil)
        #expect(!instance.isEphemeralBaseline(snapshot))
    }
}
