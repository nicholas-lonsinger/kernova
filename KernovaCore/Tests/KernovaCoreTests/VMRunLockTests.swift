import Foundation
import KernovaCommandModel
import KernovaKit
import KernovaTestSupport
import System
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// The cross-copy run lock on a VM's bundle directory: ``VMActivity`` holds it
/// exactly while the VM is neither at rest nor removed, takes it in the one
/// admission step, and refuses an operation another copy of Kernova holds the
/// bundle for before anything of the operation runs.
@Suite("VM run lock", .serialized, .caseScoped)
@MainActor
struct VMRunLockTests {
    private struct Probe: Error {}

    /// What the bodies under test saw, in place of captured mutable locals.
    @MainActor
    private final class Recorder {
        var bodyRan = false
        var heldInBody: Bool?
        var admittedFrom: VMLifecycle.Settled?
        var pendingSetupInBody: Bool?
    }

    private static let baseline = VMSnapshot(name: "Baseline", macAddress: nil)

    /// A VM whose bundle lives in `store`, which the test reads and marks as
    /// held elsewhere.
    private func makeInstance(
        _ lifecycle: VMLifecycle = .stopped,
        mutate: (inout VMConfiguration) -> Void = { _ in }
    ) -> (VMInstance, InMemoryVMBundleFiles) {
        let store = InMemoryVMBundleFiles()
        let instance = VMInstanceFixture.make(
            lifecycle: lifecycle, snapshots: VMSnapshotManifest(snapshots: [Self.baseline]), files: store,
            mutate: mutate)
        return (instance, store)
    }

    /// The invariant: this copy holds the lock exactly while the VM is neither
    /// at rest nor removed, and the store agrees.
    private func expectLockFollowsLifecycle(
        _ instance: VMInstance, _ store: InMemoryVMBundleFiles,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let lifecycle = instance.lifecycle
        let expected = !lifecycle.isAtRest && !lifecycle.isRemoved
        #expect(instance.activity.holdsRunLock == expected, "\(lifecycle)", sourceLocation: sourceLocation)
        #expect(
            store.isLockedByThisCopy(instance.bundleURL) == expected, "\(lifecycle)",
            sourceLocation: sourceLocation)
    }

    /// Brings `instance` up live through a real bring-up.
    private func startLive(_ instance: VMInstance) async throws {
        try await instance.activity.launchStartGuest(.starting(recovery: false)) { context in
            try await context.bringUp.operation.executingGuest { _ in
                context.bringUp.bindSessionForTesting(UUID())
            }
            return .rest(.live, ())
        }.resolved()
    }

    // MARK: - Refusal

    /// One operation entry point, begun from where it is admitted.
    private struct Attempt: Sendable, CustomStringConvertible {
        let description: String
        let lifecycle: VMLifecycle
        var slot = false
        var pendingSetup = false
        let run: @MainActor @Sendable (VMInstance, Recorder) async throws -> Void
    }

    nonisolated private static let attempts: [Attempt] = [
        Attempt(description: "start", lifecycle: .stopped) { instance, recorder in
            try await instance.activity.launchStartGuest(.starting(recovery: false)) { _ in
                recorder.bodyRan = true
                return .rest(.asStarted, ())
            }.resolved()
        },
        Attempt(description: "restore", lifecycle: .suspended, slot: true) { instance, recorder in
            try await instance.activity.launchStartGuest(.restoringSavedState) { _ in
                recorder.bodyRan = true
                return .rest(.asStarted, ())
            }.resolved()
        },
        Attempt(description: "setup", lifecycle: .initialBoot, pendingSetup: true) { instance, recorder in
            try instance.activity.launchBringUp(.settingUp(.linuxImageDownload)) { _ in
                recorder.bodyRan = true
                return .rest(.asStarted, ())
            }
        },
        Attempt(description: "revert", lifecycle: .stopped) { instance, recorder in
            try instance.activity.launchRevert(to: VMRunLockTests.baseline, resumesAfter: false) { _ in
                recorder.bodyRan = true
                return .rest(.asStarted, ())
            }
        },
        Attempt(description: "capture", lifecycle: .stopped) { instance, recorder in
            try await instance.activity.launchedCapture(.stopped) { _ in
                recorder.bodyRan = true
                return .rest(.asStarted, ())
            }
        },
        Attempt(description: "snapshot delete", lifecycle: .stopped) { instance, recorder in
            try await instance.activity.perform(.deletingSnapshot) { _ in
                recorder.bodyRan = true
                return .rest(.asStarted, ())
            }
        },
        Attempt(description: "discard saved state", lifecycle: .suspended, slot: true) { instance, recorder in
            try instance.activity.performNow(.discardingSavedState) { _ in
                recorder.bodyRan = true
                return .rest(.asStarted, ())
            }
        },
        Attempt(description: "disk create", lifecycle: .stopped) { instance, recorder in
            try await instance.activity.perform(.creatingStorageDisk) { _ in
                recorder.bodyRan = true
                return .rest(.asStarted, ())
            }
        },
        Attempt(description: "disk remove", lifecycle: .stopped) { instance, recorder in
            try await instance.activity.perform(.removingStorageDisk) { _ in
                recorder.bodyRan = true
                return .rest(.asStarted, ())
            }
        },
        Attempt(description: "media create", lifecycle: .stopped) { instance, recorder in
            try await instance.activity.perform(.creatingRemovableMedia) { _ in
                recorder.bodyRan = true
                return .rest(.asStarted, ())
            }
        },
        Attempt(description: "copy-out", lifecycle: .stopped) { instance, recorder in
            try instance.activity.launch(.copyingOut(.stopped)) { _ in
                recorder.bodyRan = true
                return .rest(.asStarted, ())
            }
        },
        Attempt(description: "delete", lifecycle: .stopped) { instance, recorder in
            try await instance.activity.delete { _ in recorder.bodyRan = true }
        },
    ]

    @Test(
        "Every operation on a VM another copy holds is refused before its body runs",
        arguments: attempts.indices)
    func everyOperationIsRefusedWhileHeldElsewhere(index: Int) async throws {
        let attempt = Self.attempts[index]
        let (instance, store) = makeInstance(attempt.lifecycle) {
            if attempt.pendingSetup {
                $0.linuxInstallContext = LinuxInstallContext(source: .catalogEntry(makeLinuxCatalogEntry()))
            }
        }
        if attempt.slot { try VMInstanceFixture.writeSaveFile(for: instance) }
        store.holdElsewhere(instance.bundleURL)
        let recorder = Recorder()

        await #expect(throws: VMAdmissionRefusal(refusal: .heldByAnotherCopy)) {
            try await attempt.run(instance, recorder)
        }

        #expect(!recorder.bodyRan)
        #expect(instance.lifecycle == attempt.lifecycle)
        #expect(instance.activity.heldByAnotherCopy)
        expectLockFollowsLifecycle(instance, store)
    }

    // MARK: - Invariant

    @Test("The lock is held exactly while the VM is neither at rest nor removed, after every commit and ending")
    func lockFollowsTheLifecycleThroughEveryTransition() async throws {
        let (instance, store) = makeInstance()
        let recorder = Recorder()
        expectLockFollowsLifecycle(instance, store)

        // A bring-up: held in the body, and while the guest runs.
        try await instance.activity.launchStartGuest(.starting(recovery: false)) { context in
            recorder.heldInBody = instance.activity.holdsRunLock
            try await context.bringUp.operation.executingGuest { _ in
                context.bringUp.bindSessionForTesting(UUID())
            }
            return .rest(.live, ())
        }.resolved()
        #expect(recorder.heldInBody == true)
        expectLockFollowsLifecycle(instance, store)

        // Live operations keep it.
        try await instance.activity.perform(.pausing) { context in
            try await context.pauseGuest(MockSnapshotSession(guestState: .running))
            return .rest(.live, ())
        }
        expectLockFollowsLifecycle(instance, store)
        try await instance.activity.perform(.resuming) { context in
            try await context.resumeGuest(MockSnapshotSession(guestState: .paused))
            return .rest(.live, ())
        }
        expectLockFollowsLifecycle(instance, store)

        // A session ending rests the VM and lets it go.
        let sessionID = try #require(instance.liveSessionID)
        instance.activity.deliverSessionEvent(.guestDidStop, from: sessionID)
        #expect(instance.lifecycle == .stopped)
        expectLockFollowsLifecycle(instance, store)

        // A Force Stop's ending.
        try await startLive(instance)
        let stopped = try #require(instance.liveSessionID)
        let stop = try instance.activity.forceStop {}
        instance.activity.deliverSessionEvent(.stopDidComplete, from: stopped)
        try await stop.resolved()
        #expect(instance.lifecycle == .stopped)
        expectLockFollowsLifecycle(instance, store)

        // A suspend that ends at rest.
        try await startLive(instance)
        try await instance.activity.perform(.saving) { _ in .rest(.atRest(.stopped), ()) }
        expectLockFollowsLifecycle(instance, store)

        // A re-read that fails after the lock is taken lets it go.
        let config = VMBundleLayout.configRelativePath
        store.setUnreadable(true, relativePath: config, at: instance.bundleURL)
        await #expect(throws: UnreadableConfigFile.self) {
            try await instance.activity.perform(.deletingSnapshot) { _ in .rest(.asStarted, ()) }
        }
        store.setUnreadable(false, relativePath: config, at: instance.bundleURL)
        expectLockFollowsLifecycle(instance, store)

        // A lock attempt that throws takes nothing.
        store.setLockError(Errno.noSuchFileOrDirectory, at: instance.bundleURL)
        await #expect(throws: Errno.noSuchFileOrDirectory) {
            try await instance.activity.perform(.deletingSnapshot) { _ in .rest(.asStarted, ()) }
        }
        store.setLockError(nil, at: instance.bundleURL)
        expectLockFollowsLifecycle(instance, store)

        // A body that throws.
        await #expect(throws: Probe.self) {
            try await instance.activity.perform(.creatingStorageDisk) {
                (_: borrowing VMOperationContext) throws -> VMOperationEnding<Void> in throw Probe()
            }
        }
        expectLockFollowsLifecycle(instance, store)

        // A bring-up that fails before binding a session.
        await #expect(throws: Probe.self) {
            try await instance.activity.launchStartGuest(.starting(recovery: false)) {
                (_: borrowing VMGuestStartContext) throws -> VMOperationEnding<Void> in throw Probe()
            }.resolved()
        }
        expectLockFollowsLifecycle(instance, store)

        // A launched operation, held across its whole body.
        let gate = GatedStep()
        let outcome = try instance.activity.launch(.copyingOut(.stopped)) { _ in
            try await gate.pass()
            return .rest(.asStarted, ())
        }
        try await gate.waitUntilEntered()
        expectLockFollowsLifecycle(instance, store)
        gate.release()
        try await outcome.resolved()
        expectLockFollowsLifecycle(instance, store)

        // A refused admission keeps nothing.
        await #expect(throws: VMAdmissionRefusal.self) {
            try await instance.activity.perform(.pausing) { _ in .rest(.asStarted, ()) }
        }
        expectLockFollowsLifecycle(instance, store)

        // A delete removes the VM and lets it go.
        try await instance.activity.delete { _ in }
        #expect(instance.lifecycle == .removed)
        expectLockFollowsLifecycle(instance, store)
    }

    // MARK: - Re-read before the decision

    @Test("The admission re-reads the bundle before it decides: a setup another copy finished no longer blocks a start")
    func admissionDecidesOnTheReRead() async throws {
        let (instance, store) = makeInstance(.initialBoot) {
            $0.linuxInstallContext = LinuxInstallContext(source: .catalogEntry(makeLinuxCatalogEntry()))
        }
        try VMStagedBundle.fixtureForTesting(at: instance.bundleURL, access: store)
            .update(.configuration) { $0.linuxInstallContext = nil }
        let recorder = Recorder()

        try await instance.activity.launchStartGuest(.starting(recovery: false)) { _ in
            recorder.admittedFrom = instance.lifecycle.operation?.admittedFrom
            recorder.pendingSetupInBody = instance.configuration.pendingGuestSetup != nil
            return .rest(.asStarted, ())
        }.resolved()

        #expect(recorder.admittedFrom == .rests(.stopped))
        #expect(recorder.pendingSetupInBody == false)
        #expect(instance.lifecycle == .stopped)
        expectLockFollowsLifecycle(instance, store)
    }

    @Test("A save file another copy left re-derives the VM as suspended, and refuses a cold boot over it")
    func admissionSeesASaveFileAnotherCopyLeft() async throws {
        let (instance, store) = makeInstance(.stopped)
        try VMInstanceFixture.writeSaveFile(for: instance)
        let recorder = Recorder()

        await #expect(throws: VMAdmissionRefusal(refusal: .invalidState)) {
            try await instance.activity.launchStartGuest(.starting(recovery: false)) { _ in
                recorder.bodyRan = true
                return .rest(.asStarted, ())
            }.resolved()
        }

        #expect(!recorder.bodyRan)
        #expect(instance.lifecycle == .suspended)
        expectLockFollowsLifecycle(instance, store)
    }

    // MARK: - Launch sweep

    @Test("The launch sweep of revert staging and spent suspend slots skips a bundle another copy holds")
    func stagingSweepSkipsABundleHeldElsewhere() throws {
        let files = InMemoryVMBundleFiles()
        let store = MockVMBundleMachineFiles(files: files)
        let held = VMInstanceFixture.bundleURL(for: UUID())
        let free = VMInstanceFixture.bundleURL(for: UUID())
        files.holdElsewhere(held)
        for bundleURL in [held, free] {
            try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
            try Data("spent".utf8).write(to: VMBundleLayout(bundleURL: bundleURL).spentSaveFileURL)
        }

        VMBundle.Factory(machineFiles: store).reclaimInterruptedWork(
            in: [held, free].map { VMBundleFiles(url: $0, access: files) })

        #expect(store.sweptStagingBundleURLs == [free])
        #expect(files.bundlesLockedByThisCopy.isEmpty)
        func holdsSpentSlot(_ bundleURL: URL) -> Bool {
            FileManager.default.fileExists(
                atPath: VMBundleLayout(bundleURL: bundleURL).spentSaveFileURL.path(percentEncoded: false))
        }
        #expect(!holdsSpentSlot(free))
        #expect(holdsSpentSlot(held))
    }

    // MARK: - Real directories

    @Test("The real lock rides the bundle directory across a rename, and a probe sees it until it is dropped")
    func realLockRidesTheDirectory() throws {
        let parent = TestScratchDirectory(prefix: "VMRunLockTests").url
        let bundle = parent.appendingPathComponent("V.kernova", isDirectory: true)
        let moved = parent.appendingPathComponent("Moved.kernova", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let worker = CoordinatedBundleFileAccess()

        #expect(try worker.isBundleLockedElsewhere(at: bundle) == false)
        do {
            let holder = try #require(try worker.lockBundle(at: bundle))
            #expect(try worker.isBundleLockedElsewhere(at: bundle))
            #expect(try worker.lockBundle(at: bundle) == nil)
            try FileManager.default.moveItem(at: bundle, to: moved)
            #expect(try worker.isBundleLockedElsewhere(at: moved))
            #expect(try worker.lockBundle(at: moved) == nil)
            withExtendedLifetime(holder) {}
        }
        #expect(try worker.isBundleLockedElsewhere(at: moved) == false)
        #expect(try worker.lockBundle(at: moved) != nil)
    }
}
