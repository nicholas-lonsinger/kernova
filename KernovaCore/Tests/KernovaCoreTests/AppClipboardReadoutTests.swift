import Foundation
import KernovaKit
import KernovaSynchronization
import KernovaTestSupport
import KernovaTransferProgress
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// Unit tests for `AppClipboardReadout` — the one readout the app-level surfaces
/// render across every VM, and the Cancel routing behind it.
///
/// A Cancel stops what its own readout showed: the click carries the id the bar
/// was rendered for, and it has to reach that operation through whichever VM
/// owns it rather than whatever is newest by the time it lands.
@Suite("AppClipboardReadout", .caseScoped)
@MainActor
struct AppClipboardReadoutTests {
    private func makeInstance(name: String) -> VMInstance {
        VMInstanceFixture.make(name: name, lifecycle: .running(sessionID: UUID()))
    }

    /// Stands a running, cancellable readout on `instance`, returning the
    /// operation behind it and the cell its cancel sets.
    ///
    /// The operation is returned so the caller can keep it alive: the reporter
    /// holds it weakly, and an operation nobody references has nothing left to
    /// cancel.
    private func runTransfer(
        on instance: VMInstance, gesture: ClipboardTransferGesture
    ) async throws -> (operation: ClipboardTransferOperation, cancelled: Locked<Bool>) {
        let cancelled = Locked(false)
        let operation = ClipboardTransferOperation(
            gesture: gesture, direction: .inbound, peerName: instance.name, revealDelay: 0,
            clock: GatedEngineClock(),
            onCancelRequested: { operation in
                cancelled.withLock { $0 = true }
                return operation.endCancelledIfLive()
            },
            reporter: instance.clipboardTransfers)
        // With no reveal delay, its first transfer opens the bar.
        operation.unitBegan(id: 1, expectedBytes: 2)
        try await drainMainQueue()
        return (operation, cancelled)
    }

    // MARK: - Cancel routing

    @Test("Cancel reaches the VM the readout's id belongs to, not the newest one")
    func cancelRoutesToTheOwningVM() async throws {
        let older = makeInstance(name: "Build VM")
        let newer = makeInstance(name: "CI VM")
        let shown = try await runTransfer(on: older, gesture: .paste)
        let latest = try await runTransfer(on: newer, gesture: .paste)

        #expect(AppClipboardReadout.cancel(shown.operation.id, in: [older, newer]))

        // Through the owning VM's reporter, which is what turns the id back into
        // the operation and asks it to stop.
        #expect(shown.cancelled.withLock { $0 })
        #expect(!latest.cancelled.withLock { $0 })
        withExtendedLifetime((shown.operation, latest.operation)) {}
    }
}
