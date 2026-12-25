import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// The steps a write of a live guest's state takes over its session: the
/// pause and resume around it, and the passthrough accessories swept off first.
@Suite("Live state capture", .caseScoped)
@MainActor
struct VMLiveStateCaptureTests {
    // MARK: - Suspending

    /// Suspends `instance` over `session` inside the save operation the VM
    /// admits.
    private func suspend(_ instance: VMInstance, over session: MockSnapshotSession) async throws {
        try await instance.activity.perform(.saving) { context in
            try await VMLiveStateCapture.suspend(context, session: session)
        }
    }

    /// How many times the session-end rule settled a VM's session.
    @MainActor
    private final class Settlements {
        var count = 0
    }

    @Test(
        "A suspend whose save returned keeps its slot and parks the session, settling it with no session-end rule — also when Virtualization stopped the session with an error since",
        arguments: [false, true])
    func completeSuspendParksTheSession(sessionStoppedWithError: Bool) async throws {
        let sessionID = UUID()
        let instance = VMInstanceFixture.make(lifecycle: .running(sessionID: sessionID))
        let settlements = Settlements()
        // The rule an Ephemeral VM answers with its baseline revert.
        instance.activity.onUnsettledSession = {
            settlements.count += 1
            return []
        }
        let session = MockSnapshotSession(guestState: .running, writesStateFile: true)
        if sessionStoppedWithError {
            // `didStopWithError`'s main-actor hop landing before the save's
            // continuation: the platform reported the save complete first.
            await session.setAfterSave {
                await MainActor.run {
                    instance.activity.deliverSessionEvent(
                        .didStopWithError(NSError(domain: "VZErrorDomain", code: 1)), from: sessionID)
                }
            }
        }

        try await suspend(instance, over: session)

        #expect(instance.hasSaveFile)
        #expect(instance.lifecycle.standing == .rests(.suspended))
        #expect(!instance.hostState.hasUnsettledSession)
        #expect(settlements.count == 0)
    }

    // MARK: - Failing to suspend

    /// A VM in a library whose session holds one passthrough accessory, attached
    /// the way every attach is.
    private struct AccessoryFixture {
        /// Kept for the test's length: the VM reads what it holds from it.
        let library: VMLibrary
        let instance: VMInstance
    }

    private func instanceHoldingAccessory(_ lifecycle: VMLifecycle, sessionID: UUID) async throws -> AccessoryFixture {
        let accessories = MockUSBAccessoryService()
        let libraryLifecycle = makeTestLifecycle(usbAccessoryPassthrough: .available(accessories))
        let library = makeWiredLibrary(lifecycle: libraryLifecycle)
        let instance = library.registerFixture(lifecycle: lifecycle)
        instance.beginSessionContextForTesting()
        accessories.accessories.append(MockUSBAccessoryService.accessory(registryID: 1, serial: "SER0"))
        accessories.nextDeviceID = UUID()
        try await libraryLifecycle.attachUSBAccessory(1, to: instance, for: sessionID)
        return AccessoryFixture(library: library, instance: instance)
    }

    /// Where a suspend fails.
    enum FailingStep { case detach, pause, save, saveAsTheSessionEnds }

    @Test(
        "A suspend that fails leaves the guest on its session as it was found and no slot behind, resting the VM stopped only when the session ended",
        arguments: [
            (.detach, .running), (.detach, .paused), (.pause, .running), (.save, .running), (.save, .paused),
            (.saveAsTheSessionEnds, .running),
        ] as [(FailingStep, MockSnapshotSession.GuestState)])
    func failedSuspendKeepsTheGuest(at step: FailingStep, found: MockSnapshotSession.GuestState) async throws {
        let sessionID = UUID()
        let lifecycle: VMLifecycle =
            found == .paused ? .livePaused(sessionID: sessionID) : .running(sessionID: sessionID)
        let fixture = try await instanceHoldingAccessory(lifecycle, sessionID: sessionID)
        let instance = fixture.instance
        let session = MockSnapshotSession(guestState: found, writesStateFile: true)
        let error = VMSessionError.usbControllerUnavailable
        switch step {
        case .detach:
            await session.setDetachError(error)
        case .pause:
            await session.setPauseError(error)
        case .save:
            await session.setSaveError(error)
        case .saveAsTheSessionEnds:
            await session.setAfterSave {
                await MainActor.run {
                    instance.activity.deliverSessionEvent(
                        .didStopWithError(NSError(domain: "VZErrorDomain", code: 1)), from: sessionID)
                }
            }
            await session.setSaveError(error)
        }

        await #expect(throws: VMSessionError.self) { try await suspend(instance, over: session) }

        #expect(!instance.hasSaveFile)
        #expect(instance.failure?.kind == .suspend)
        if step == .saveAsTheSessionEnds {
            #expect(instance.lifecycle.standing == .rests(.stopped))
        } else {
            #expect(instance.lifecycle.standing == lifecycle.standing)
            #expect(await session.guestState == found)
        }
    }
}
