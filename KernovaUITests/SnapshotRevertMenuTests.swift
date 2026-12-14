import AppKit
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport
@testable import KernovaUI

@Suite("SnapshotRevertMenu Tests", .caseScoped)
@MainActor
struct SnapshotRevertMenuTests {
    @Test("Each item performs the revert to its snapshot on the VM it was built for")
    func itemsCarryTheirInvocation() throws {
        let viewModel = makeLibraryViewModel(preferences: makeTestPreferences())
        let instance = VMInstanceFixture.make(name: "Revert VM", lifecycle: .stopped)
        let snapshot = VMSnapshot(
            name: "Only", createdAt: Date(timeIntervalSince1970: 1_700_000_000), macAddress: nil)
        instance.seedSnapshotManifest(VMSnapshotManifest(snapshots: [snapshot]))

        let menu = NSMenu()
        SnapshotRevertMenu.rebuild(
            menu, for: instance, entries: SnapshotRevertMenu.entries(for: instance, viewModel: viewModel))

        let invocation = try #require(menu.items.first?.representedObject as? VMCommandInvocation)
        #expect(invocation.command == .revertToSnapshot(snapshot))
        guard case .vm(let subject) = invocation.subject else {
            Issue.record("The item is not about a VM")
            return
        }
        #expect(subject === instance)
    }
}
