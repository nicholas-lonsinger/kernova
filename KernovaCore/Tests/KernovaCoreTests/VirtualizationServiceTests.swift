import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

@Suite("VirtualizationService Tests", .caseScoped)
@MainActor
struct VirtualizationServiceTests {
    private let engine: FakeVMEngine
    private let service: VirtualizationService
    private let scratch = TestScratchDirectory(prefix: "VirtualizationServiceTests")

    init() {
        engine = FakeVMEngine()
        service = .testing(on: engine)
    }

    // MARK: - A bundle that moves under an operation

    /// A VM placed at `lifecycle` holding a suspend slot, and the place its bundle moves
    /// to — where the library follows it once a listing finds it there —
    /// holding one too, standing in for the slot the move carried along.
    private func vmWithMovedBundle(
        lifecycle: VMLifecycle
    ) throws -> (instance: VMInstance, moved: URL) {
        let files = InMemoryVMBundleFiles()
        let factory = VMBundle.Factory(machineFiles: MockVMBundleMachineFiles())
        let instance = VMInstanceFixture.make(lifecycle: lifecycle, files: files, bundleFactory: factory)
        let movedURL = scratch.url
            .appendingPathComponent("Moved.kernova", isDirectory: true)
        files.seed(instance.configuration, at: movedURL)
        for bundleURL in [instance.bundleURL, movedURL] {
            try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
            try Data("suspend slot".utf8).write(to: VMBundleLayout(bundleURL: bundleURL).saveFileURL)
        }
        return (instance, movedURL)
    }

    @Test("A restore whose bundle moves mid-restore drops the slot where the bundle now is")
    func restoreWhoseBundleMovesMidRestoreFollowsTheBundle() async throws {
        let (instance, moved) = try vmWithMovedBundle(lifecycle: .suspended)
        let original = instance.bundleLayout
        let movedLayout = VMBundleLayout(bundleURL: moved)
        let session = FakeVMSession(guestState: .paused)
        await session.setAfterRestore {
            await MainActor.run { instance.bundle.relocate(to: moved) }
        }

        try await instance.activity.launchStartGuest(.restoringSavedState) { context in
            context.bringUp.bindSessionForTesting(UUID())
            try await VirtualizationService.restoreSavedState(
                instance, context.bringUp.operation, session: session,
                isProtectedDataAvailable: { true })
            return .rest(.live, ())
        }.resolved()

        #expect(await session.restoredStateURLs == [original.saveFileURL])
        #expect(!movedLayout.hasSaveFile)
        #expect(!holdsSpentSlot(movedLayout))
        #expect(original.hasSaveFile)
    }

    // MARK: - The unsettled-session marker on the production paths

    private struct Probe: Error {}

    private func holdsSpentSlot(_ layout: VMBundleLayout) -> Bool {
        FileManager.default.fileExists(atPath: layout.spentSaveFileURL.path(percentEncoded: false))
    }

    /// Makes `instance`'s bundle directory read-only, so no file in it can be
    /// moved or removed; the returned closure puts its permissions back.
    private static func lockBundleDirectory(of instance: VMInstance) throws -> () -> Void {
        let bundlePath = instance.bundleURL.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: bundlePath)
        return {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: bundlePath)
        }
    }

    /// Restores `instance` from its slot over `session` inside the bring-up the
    /// VM admits, through the production restore.
    private func restore(_ instance: VMInstance, over session: FakeVMSession) async throws {
        try await instance.activity.launchStartGuest(.restoringSavedState) { context in
            context.bringUp.bindSessionForTesting(UUID())
            try await VirtualizationService.restoreSavedState(
                instance, context.bringUp.operation, session: session,
                isProtectedDataAvailable: { true })
            return .rest(.live, ())
        }.resolved()
    }

    @Test("A spend the file system refuses keeps the guest from executing")
    func refusedSpendKeepsTheGuestFromExecuting() async throws {
        let instance = VMInstanceFixture.make(lifecycle: .suspended)
        try VMInstanceFixture.writeSaveFile(for: instance)
        let session = FakeVMSession(guestState: .paused)
        let unlock = try Self.lockBundleDirectory(of: instance)
        defer { unlock() }

        await #expect(throws: (any Error).self) { try await restore(instance, over: session) }

        #expect(!(await session.calls).contains("resume"))
        #expect(instance.hasSaveFile)
        #expect(!instance.hostState.hasUnsettledSession)
        #expect(instance.lifecycle.standing == .rests(.suspended))
        #expect(instance.failure?.kind == .resume)
    }

    @Test("A restore whose bundle Finder moved away, unfollowed, runs no guest and leaves the slot with the bundle")
    func restoreAfterAnUnfollowedMoveRunsNoGuest() async throws {
        let instance = VMInstanceFixture.make(lifecycle: .suspended)
        try VMInstanceFixture.writeSaveFile(for: instance)
        let bundleURL = instance.bundleURL
        let moved = bundleURL.deletingLastPathComponent()
            .appendingPathComponent("Moved-\(UUID().uuidString).kernova", isDirectory: true)
        let session = FakeVMSession(guestState: .paused)
        // Once VZ has loaded the slot, with no rescan to follow the move.
        await session.setAfterRestore {
            try? FileManager.default.moveItem(at: bundleURL, to: moved)
        }

        let error = await #expect(throws: VirtualizationError.self) {
            try await restore(instance, over: session)
        }

        guard case .restoreFailed(let underlying, _)? = error,
            case VirtualizationError.noSaveFile = underlying
        else {
            Issue.record("refused with \(String(describing: error))")
            return
        }
        #expect(!(await session.calls).contains("resume"))
        #expect(VMBundleLayout(bundleURL: moved).hasSaveFile)
    }

    @Test("A session resumed from a slot rests stopped at its end even when the spent slot's removal is refused")
    func refusedSpentSlotRemovalStillRestsStopped() async throws {
        let instance = VMInstanceFixture.make(lifecycle: .suspended)
        try VMInstanceFixture.writeSaveFile(for: instance)
        let session = FakeVMSession(guestState: .paused)
        let unlock = UnlockBox()
        defer { unlock.run() }
        await session.setBeforeResume {
            await MainActor.run { unlock.action = try? Self.lockBundleDirectory(of: instance) }
        }

        try await restore(instance, over: session)
        unlock.run()
        instance.activity.handleSessionEvent(.guestDidStop)

        #expect(instance.lifecycle == .stopped)
        #expect(!instance.hasSaveFile)
        // Left for the launch pass.
        #expect(holdsSpentSlot(instance.bundleLayout))
    }

    /// The permissions to put back once a test's `setBeforeResume` locked the
    /// bundle directory.
    @MainActor
    private final class UnlockBox {
        var action: (() -> Void)?
        func run() {
            action?()
            action = nil
        }
    }

    @Test("A restore VZ refuses fails before any mark, keeping the slot and the marker as they were")
    func refusedRestoreLeavesTheMarkerAndSlot() async throws {
        let instance = VMInstanceFixture.make(lifecycle: .suspended)
        try VMInstanceFixture.writeSaveFile(for: instance)
        let session = FakeVMSession(guestState: .paused)
        await session.setRestoreError(Probe())

        await #expect(throws: (any Error).self) { try await restore(instance, over: session) }

        #expect(!(await session.calls).contains("resume"))
        #expect(!instance.hostState.hasUnsettledSession)
        #expect(instance.hasSaveFile)
    }

    @Test("A resume that fails after the mark retracts it, keeping the slot")
    func failedResumeRetractsTheMark() async throws {
        let instance = VMInstanceFixture.make(lifecycle: .suspended)
        try VMInstanceFixture.writeSaveFile(for: instance)
        let session = FakeVMSession(guestState: .paused)
        await session.setResumeError(Probe())

        await #expect(throws: (any Error).self) { try await restore(instance, over: session) }

        #expect(!instance.hostState.hasUnsettledSession)
        #expect(instance.hasSaveFile)
        #expect(!holdsSpentSlot(instance.bundleLayout))
    }

    @Test("A mark the guest never executed under is retracted to the value it replaced")
    func retractionRestoresThePriorMarker() async throws {
        // Live, so its session is already marked.
        let instance = VMInstanceFixture.make(lifecycle: .livePaused(sessionID: UUID()))
        #expect(instance.hostState.hasUnsettledSession)

        await #expect(throws: Probe.self) {
            try await instance.activity.perform(.resuming) { context in
                try await context.executingGuest { _ in throw Probe() }
                return .rest(.asStarted, ())
            }
        }

        #expect(instance.hostState.hasUnsettledSession)
    }

    /// A Linux agent whose disk is written into `scratch`, and a service and products bundling it.
    private func linuxAgentProducts() throws -> (VirtualizationService, AppBundleProducts, GuestAgentDiskCache) {
        try FileManager.default.createDirectory(at: scratch.url, withIntermediateDirectories: true)
        let agent = scratch.url.appending(path: "kernova-agent")
        try Data(repeating: 0x7F, count: 4096).write(to: agent)
        // This bundle carries none of KernovaCore's resources, so the disk's other files are stand-ins.
        let files = scratch.url.appending(path: "LinuxAgentDisk")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        for name in ["agent-disk.sh", "README.txt", "LICENSES.txt"] {
            try Data(name.utf8).write(to: files.appending(path: name))
        }
        let cache = GuestAgentDiskCache(directory: scratch.url.appending(path: "GuestAgentDisks"), files: files)
        // The app's disk, as the agent's first mount leaves it.
        try FileManager.default.createDirectory(
            at: cache.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("the app's disk".utf8).write(to: cache.url)
        let products = AppBundleProducts(
            bundleURL: AppBundleProducts.testing.bundleURL, hostVersion: "1.0", buildNumber: "1",
            guestAgents: .linux(agent: agent, disk: cache))
        let service = VirtualizationService(
            engine: FakeVMEngine(), guestAgents: products.guestAgents, isProtectedDataAvailable: { true })
        return (service, products, cache)
    }

    @Test("A restore leaves the copy the state was saved with as it was, whatever the app's disk holds now")
    func restoreKeepsTheSavedCopy() async throws {
        let (service, products, cache) = try linuxAgentProducts()
        let path = cache.url.path(percentEncoded: false)
        let item = RemovableMediaItem(path: path, readOnly: true)
        let instance = VMInstanceFixture.make(lifecycle: .suspended, bundleProducts: products) {
            $0.removableMedia = [item]
        }
        try VMInstanceFixture.writeSaveFile(for: instance)
        let copy = instance.bundleLayout.guestAgentDiskCopyURL(for: item)
        try FileManager.default.createDirectory(
            at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("the saved copy".utf8).write(to: copy)
        try Data("a later build's disk".utf8).write(to: cache.url)

        try await start(instance, .restoringSavedState, on: service)

        #expect(try Data(contentsOf: copy) == Data("the saved copy".utf8))
        #expect(instance.configuration.removableMedia?.map(\.path) == [path])
    }

    // MARK: - Warm capture over a session that goes away

    /// How an operation's session had ended at some moment mid-operation.
    @MainActor
    private final class SessionEndRecord {
        var end: VMSessionEnd?
    }

    /// Captures `snapshot` from `instance`'s live session inside the capture
    /// operation the VM admits.
    @discardableResult
    private func captureWarm(
        _ instance: VMInstance, snapshot: VMSnapshotCaptureRequest, session: FakeVMSession
    ) async throws -> VMSnapshot {
        try await instance.activity.launchedCapture(.live) { context in
            try await VirtualizationService.captureWarmSnapshot(
                instance, context, snapshot: snapshot, session: session)
        }
    }

    @Test("A guest that dies mid-capture leaves the VM where the session's end put it, not running")
    func warmCaptureDoesNotHandTheVMBackToADeadSession() async throws {
        let sessionID = UUID()
        let store = MockVMBundleMachineFiles()
        let instance = VMInstanceFixture.make(
            lifecycle: .running(sessionID: sessionID), bundleFactory: VMBundle.Factory(machineFiles: store))
        let session = FakeVMSession(guestState: .running)
        let snapshot = VMSnapshotCaptureRequest(name: "Before the update")
        let whileCapturing = SessionEndRecord()
        // `didStopWithError` lands while the disks copy, exactly as a guest
        // shutdown or a VZ error does — and `resumeIfPaused` returns rather than
        // throwing once the guest is no longer paused, so the capture itself
        // still succeeds.
        await session.setAfterSave {
            await MainActor.run {
                instance.activity.handleSessionEvent(
                    .didStopWithError(
                        NSError(
                            domain: "test", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "The guest stopped."])))
                whileCapturing.end = instance.lifecycle.sessionEnd
            }
        }

        try await captureWarm(instance, snapshot: snapshot, session: session)

        // The capture kept holding the VM: the session's end only marked it.
        #expect(whileCapturing.end == .stoppedWithError(message: "The guest stopped."))
        // The snapshot is complete — its state and disks were both written
        // before the guest went away — so the caller records it.
        #expect(store.capturedPaths[snapshot.id] != nil)
        // And the VM rests stopped, the error beside it, rather than claiming
        // a session nothing holds.
        #expect(instance.status == .stopped)
        #expect(instance.failure == VMFailureReport.titled(.stoppedWithError, "The guest stopped."))
        #expect(!instance.hasLiveVirtualMachine)
        #expect(instance.activity.decide(.start(recovery: false), posture: .commit) == .admit)
        #expect(instance.activity.decide(.sessionAction(.requestStop), posture: .commit) != .admit)
    }

    @Test("A warm snapshot carries the VM's copy of the installer disk with its other files")
    func warmSnapshotCarriesTheInstallerCopy() async throws {
        let store = MockVMBundleMachineFiles()
        let library = makeWiredLibrary(machineFiles: store)
        let sessionID = UUID()
        let path = try #require(BundledGuestAgents.testing.macOSInstallerDiskImageURL).path(percentEncoded: false)
        let installer = RemovableMediaItem(path: path, readOnly: true)
        let instance = library.registerFixture(guestOS: .macOS, lifecycle: .running(sessionID: sessionID)) {
            $0.removableMedia = [installer]
        }
        instance.beginSessionContextForTesting()
        try await GuestAgentDiskCopies.make(
            of: URL(filePath: path), at: instance.bundleLayout.guestAgentDiskCopyURL(for: installer))

        let captured = try await captureWarm(
            instance, snapshot: VMSnapshotCaptureRequest(name: "With the disk"),
            session: FakeVMSession(guestState: .running))

        #expect(store.capturedPaths[captured.id]?.contains(VMBundleLayout.guestAgentDiskRelativePath) == true)
        let snapshotFile = VMBundleFiles(url: instance.bundleURL, access: instance.bundle.fileAccessForTesting)
        let capturedConfiguration = try snapshotFile.snapshotConfiguration(
            id: captured.id, owner: .snapshot(vm: instance.configuration.name, snapshot: "With the disk"))
        #expect(capturedConfiguration.removableMedia == [installer])
        // The guest keeps its disk: the capture neither detached nor moved it.
        #expect(instance.configuration.removableMedia == [installer])
    }

    // MARK: - Snapshot revert

    /// A bundle holding one snapshot's captured disk, saved state and
    /// configuration, plus the VM's own files.
    private struct RevertFixture {
        let instance: VMInstance
        let snapshot: VMSnapshot
        /// Holds the instance, as the library a revert hands the written
        /// configuration to.
        let library: VMLibrary
    }

    /// A cold snapshot holds no saved state. A VM placed live holds one of
    /// `engine`'s sessions.
    private func makeRevertFixture(
        lifecycle: VMLifecycle = .stopped, kind: VMSnapshotKind = .warm
    ) throws -> RevertFixture {
        let snapshot = VMSnapshot(name: "Before the update", kind: kind, macAddress: nil)
        let library = makeWiredLibrary(
            machineFiles: VMBundleMachineFiles(fileSystem: MockFileSystem(), platform: FakePlatformFiles()),
            lifecycle: makeTestLifecycle(virtualization: engine))
        let instance = try library.registerOnDiskFixture(
            name: "Revert VM", lifecycle: lifecycle, snapshots: VMSnapshotManifest(snapshots: [snapshot])
        ) {
            $0.memorySizeInGB = .gibibytes(16)
        }
        let layout = instance.bundleLayout
        try Data("live-disk".utf8).write(to: layout.diskImageURL)

        // The capture: taken while the VM had 8 GB and a second disk.
        var capturedConfiguration = instance.configuration
        capturedConfiguration.memorySizeInGB = .gibibytes(8)
        let extraID = UUID()
        capturedConfiguration.storageDisks = [
            StorageDisk(path: "Disk.asif", isInternal: true),
            StorageDisk(
                id: extraID, path: "AdditionalDisks/\(extraID.uuidString).asif", isInternal: true),
        ]
        let snapshotLayout = layout.snapshotLayout(id: snapshot.id)
        try FileManager.default.createDirectory(
            at: snapshotLayout.bundleURL.appendingPathComponent("AdditionalDisks"), withIntermediateDirectories: true)
        try Data("captured-disk".utf8).write(to: snapshotLayout.diskImageURL)
        try Data("captured-extra".utf8).write(
            to: snapshotLayout.bundleURL.appendingPathComponent("AdditionalDisks/\(extraID.uuidString).asif"))
        if kind == .warm {
            try Data("captured-state".utf8).write(to: snapshotLayout.saveFileURL)
        }
        try VMConfiguration.makeJSONEncoder().encode(capturedConfiguration)
            .write(to: snapshotLayout.configURL)

        return RevertFixture(instance: instance, snapshot: snapshot, library: library)
    }

    @Test("A revert to a state captured with the installer disk gives the VM its own copy from the snapshot's")
    func revertGivesTheVMItsOwnCopy() async throws {
        let fixture = try makeRevertFixture()
        let layout = fixture.instance.bundleLayout
        let item = RemovableMediaItem(path: "/app/agent.iso", readOnly: true)
        let snapshotCopy = layout.snapshotLayout(id: fixture.snapshot.id).guestAgentDiskCopyURL(for: item)
        try FileManager.default.createDirectory(
            at: snapshotCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("the snapshot's copy".utf8).write(to: snapshotCopy)

        try await revert(fixture)

        let copy = layout.guestAgentDiskCopyURL(for: item)
        #expect(try Data(contentsOf: copy) == Data("the snapshot's copy".utf8))
        // The snapshot keeps its own, for the next revert.
        #expect(FileManager.default.fileExists(atPath: snapshotCopy.path(percentEncoded: false)))
    }

    /// Reverts `fixture`'s VM to the fixture's snapshot inside the revert
    /// bring-up the VM admits, handing the written configuration to
    /// `commitConfiguration`, or to the fixture's library.
    private func revert(
        _ fixture: RevertFixture, resumesAfter: Bool = false,
        commitConfiguration: (@MainActor (borrowing VMEditPermit, VMSnapshotRestorePlan) throws -> Void)? = nil
    ) async throws {
        let commit =
            commitConfiguration ?? { permit, plan in
                try fixture.library.commitRevertedConfiguration(plan, permit)
            }
        try await fixture.instance.activity.launchRevert(to: fixture.snapshot, resumesAfter: resumesAfter) {
            context in
            try await service.revertToSnapshot(
                fixture.instance, context, commitConfiguration: commit)
        }.resolved()
    }

    /// Captures `snapshot` from `instance` inside the capture operation the VM
    /// admits, in the mode its state offers.
    private func capture(
        _ instance: VMInstance, _ snapshot: VMSnapshotCaptureRequest
    ) async throws -> VMSnapshot {
        let mode = try #require(instance.snapshotCaptureMode)
        return try await instance.activity.launchedCapture(mode) { context in
            try await service.takeSnapshot(instance, context, snapshot: snapshot)
        }
    }

    // MARK: - Device shape

    private nonisolated static let noSocketDevice = VMDeviceShape(virtioSocketDevice: false)

    @Test("An incomplete snapshot is refused before the live VM is torn down")
    func revertRefusesBeforeTearingTheVMDown() async throws {
        let fixture = try makeRevertFixture(lifecycle: .running(sessionID: UUID()))
        // The snapshot loses the file its own configuration names, so the
        // pre-flight refuses.
        let snapshotLayout = fixture.instance.bundleLayout.snapshotLayout(id: fixture.snapshot.id)
        try FileManager.default.removeItem(at: snapshotLayout.diskImageURL)

        await #expect(throws: VMSnapshotError.self) {
            try await revert(fixture)
        }

        // Untouched: no `.restoring`, no resting status applied, and the VM's
        // own disk still holds what the live guest wrote.
        #expect(fixture.instance.status == .running)
        let liveDisk = try Data(contentsOf: fixture.instance.bundleLayout.diskImageURL)
        #expect(String(decoding: liveDisk, as: UTF8.self) == "live-disk")
    }

    /// The text of the file at `url`, `nil` when there is none.
    private func contents(of url: URL) -> String? {
        (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test("A revert whose configuration commit fails leaves the disks and suspend slot untouched")
    func revertWhoseCommitFailsTouchesNoFile() async throws {
        let fixture = try makeRevertFixture(lifecycle: .suspended)
        let layout = fixture.instance.bundleLayout
        try Data("own-suspend-slot".utf8).write(to: layout.saveFileURL)
        struct CommitFailed: Error {}

        await #expect(throws: CommitFailed.self) {
            try await revert(fixture) { _, _ in throw CommitFailed() }
        }

        #expect(contents(of: layout.diskImageURL) == "live-disk")
        #expect(contents(of: layout.saveFileURL) == "own-suspend-slot")
        #expect(fixture.instance.configuration.memorySizeInGB == .gibibytes(16))
        #expect(!FileManager.default.fileExists(atPath: layout.restoreStagingURL.path(percentEncoded: false)))
        #expect(fixture.instance.lifecycle == .suspended)
    }

    @Test("A revert of a running VM stops its session before staging a file, and rests stopped on a cold snapshot")
    func revertStopsTheSessionBeforeStaging() async throws {
        let session = UUID()
        let fixture = try makeRevertFixture(lifecycle: .running(sessionID: session), kind: .cold)
        let layout = fixture.instance.bundleLayout
        // The stop stays in flight until this test delivers its completion.
        engine.forceStopCompletes = false

        let reverting = Task { try await revert(fixture) }
        try await engine.forceStopSent.wait { engine.forceStopCallCount == 1 }

        #expect(!FileManager.default.fileExists(atPath: layout.restoreStagingURL.path(percentEncoded: false)))
        #expect(contents(of: layout.diskImageURL) == "live-disk")
        #expect(fixture.instance.liveSessionID == session)

        fixture.instance.activity.deliverSessionEvent(.stopDidComplete, from: session)
        try await reverting.joined()

        #expect(contents(of: layout.diskImageURL) == "captured-disk")
        #expect(fixture.instance.configuration.memorySizeInGB == .gibibytes(8))
        #expect(!fixture.instance.hasSaveFile)
        #expect(fixture.instance.lifecycle == .stopped)
        #expect(fixture.instance.session == nil)
        #expect(engine.startCallCount == 0)
    }

    @Test("A revert that resumes comes back live on a new session restored from the snapshot's saved state")
    func revertThatResumesRestoresANewSession() async throws {
        let replaced = UUID()
        let fixture = try makeRevertFixture(lifecycle: .running(sessionID: replaced))
        let layout = fixture.instance.bundleLayout
        var stateAsGuestExecuted: String?
        engine.whenGuestExecutes = { stateAsGuestExecuted = contents(of: layout.spentSaveFileURL) }

        try await revert(fixture, resumesAfter: true)

        let session = try #require(engine.sessions.first)
        #expect(engine.sessions.count == 1)
        #expect(session.id != replaced)
        #expect(fixture.instance.session === session)
        #expect(fixture.instance.lifecycle == .running(sessionID: session.id))
        #expect(await session.calls == ["restoreMachineState", "resume"])
        #expect(await session.restoredStateURLs == [layout.saveFileURL])
        // Loaded from the slot, which the guest's execution spends.
        #expect(stateAsGuestExecuted == "captured-state")
        #expect(!fixture.instance.hasSaveFile)
        #expect(engine.configurationAtStart?.memorySizeInGB == .gibibytes(8))
        #expect(contents(of: layout.diskImageURL) == "captured-disk")
    }

    @Test("A revert whose session can't be stopped ends the session itself and lands the files")
    func revertWhoseStopFailsStillLands() async throws {
        let fixture = try makeRevertFixture(lifecycle: .running(sessionID: UUID()))
        let layout = fixture.instance.bundleLayout
        engine.forceStopError = Probe()
        var liveAsTheFilesCommit: Bool?

        try await revert(fixture) { permit, plan in
            liveAsTheFilesCommit = fixture.instance.hasLiveVirtualMachine
            try fixture.library.commitRevertedConfiguration(plan, permit)
        }

        #expect(engine.forceStopCallCount == 1)
        #expect(liveAsTheFilesCommit == false)
        #expect(fixture.instance.session == nil)
        #expect(!fixture.instance.hasLiveVirtualMachine)
        #expect(contents(of: layout.diskImageURL) == "captured-disk")
        #expect(contents(of: layout.saveFileURL) == "captured-state")
        #expect(fixture.instance.lifecycle == .suspended)
    }

    // MARK: - Cold snapshots

    @Test("A capture of a stopped VM writes the disks, no saved state, and rests stopped")
    func coldCaptureWritesDisksAndRestsStopped() async throws {
        let fixture = try makeRevertFixture()
        let snapshot = VMSnapshotCaptureRequest(name: "Before first boot")

        _ = try await capture(fixture.instance, snapshot)

        let snapshotLayout = fixture.instance.bundleLayout.snapshotLayout(id: snapshot.id)
        let captured = try Data(contentsOf: snapshotLayout.diskImageURL)
        #expect(String(decoding: captured, as: UTF8.self) == "live-disk")
        #expect(!snapshotLayout.hasSaveFile)
        #expect(fixture.instance.status == .stopped)
    }

    // MARK: - Suspended-state snapshots

    /// The capture is offered by ``VMInstance/snapshotCaptureMode``, which reads
    /// the slot rather than the rest, so the capture itself has to take every
    /// VM that offer admits — otherwise Take Snapshot is offered, confirmed and
    /// then refused for the state it was offered in.
    @Test(
        "A suspended-state capture takes any VM resting on a slot, whatever lifecycle it rests at",
        arguments: [VMLifecycle.stopped, VMLifecycle.stopped.holdingFailure(.resume, "Restore failed.")])
    func suspendedCaptureFollowsTheSlotNotTheRest(lifecycle: VMLifecycle) async throws {
        let fixture = try makeRevertFixture(lifecycle: lifecycle)
        try Data("bundle-suspend-slot".utf8).write(to: fixture.instance.bundleLayout.saveFileURL)
        #expect(fixture.instance.snapshotCaptureMode == .suspended)
        let snapshot = VMSnapshotCaptureRequest(name: "Suspended")

        _ = try await capture(fixture.instance, snapshot)

        let snapshotLayout = fixture.instance.bundleLayout.snapshotLayout(id: snapshot.id)
        let capturedSlot = try Data(contentsOf: snapshotLayout.saveFileURL)
        #expect(String(decoding: capturedSlot, as: UTF8.self) == "bundle-suspend-slot")
        // The slot is still there, so the VM keeps offering the session it
        // names — the capture consumed nothing and moved nothing.
        #expect(fixture.instance.hasSaveFile)
        #expect(fixture.instance.lifecycle.standing == .rests(.suspended))
        #expect(fixture.instance.lifecycle.failure == lifecycle.failure)
    }

    // MARK: - Start

    /// Brings `instance` up by `kind` inside the bring-up the VM admits,
    /// running the real start body.
    private func start(
        _ instance: VMInstance, _ kind: VMGuestStartKind = .starting(recovery: false),
        on service: VirtualizationService? = nil
    ) async throws {
        let service = service ?? self.service
        try await instance.activity.launchStartGuest(kind) { context in
            switch try await service.start(instance, context, provisioning: nil) {
            case .rest(let rest, _): .rest(rest, ())
            case .failed(let rest, let error): .failed(rest, error)
            }
        }.resolved()
    }

    @Test("A cold boot binds the session the engine made and leaves the VM running on it")
    func coldBootRunsOnTheEnginesSession() async throws {
        let instance = VMInstanceFixture.make()

        try await start(instance)

        let session = try #require(engine.sessions.first)
        #expect(engine.sessions.count == 1)
        #expect(instance.session === session)
        #expect(instance.lifecycle == .running(sessionID: session.id))
        #expect(await session.calls == ["start"])
        #expect(engine.lastStartRoute == .coldBoot)
    }

    // MARK: - Duplicate Identity at Bring-Up

    /// Two VMs on one MAC address and network, in one wired library, with the
    /// first live — the refusal the bring-up test below expects.
    private func makeLiveMACPair(
        restingAt lifecycle: VMLifecycle
    ) -> (library: VMLibrary, resting: VMInstance, live: VMInstance) {
        let library = makeWiredLibrary()
        let resting = library.registerFixture(name: "Resting", lifecycle: lifecycle) {
            $0.networkEnabled = true
            $0.macAddress = "aa:bb:cc:dd:ee:40"
        }
        let live = library.registerFixture(name: "Live", lifecycle: .running(sessionID: UUID())) {
            $0.networkEnabled = true
            $0.macAddress = "aa:bb:cc:dd:ee:40"
        }
        return (library, resting, live)
    }

    /// The identity conflict a refusal carries, or `nil` for any other error.
    private func identityConflict(in error: (any Error)?) -> VMIdentityConflict? {
        guard case .identityConflict(let conflict)? = (error as? VMAdmissionRefusal)?.refusal
        else { return nil }
        return conflict
    }

    @Test("A restore onto a live identity is refused, keeping the saved state")
    func coldResumeRefusesALiveIdentityKeepingTheSavedState() async throws {
        let (library, resting, live) = makeLiveMACPair(restingAt: .suspended)
        try VMInstanceFixture.writeSaveFile(for: resting)

        let refusal = await #expect(throws: VMAdmissionRefusal.self) {
            try await start(resting, .restoringSavedState)
        }

        #expect(identityConflict(in: refusal)?.other === live)
        #expect(resting.lifecycle == .suspended)
        #expect(resting.hasSaveFile)
        #expect(resting.sessionContext == nil)
        withExtendedLifetime(library) {}
    }

    // MARK: - Rests After a Failed Bring-up

    /// Fails a bring-up of `kind` on `instance` with `error`, answering where
    /// the VM rests.
    private func restAfterFailedBringUp(
        _ kind: VMBringUpKind, on instance: VMInstance, with error: any Error
    ) async throws -> VMLifecycle {
        _ = try await instance.activity.launchAnyBringUp(kind) {
            (_: borrowing VMBringUpContext) -> VMOperationEnding<Void> in
            throw error
        }.resolution()
        return instance.lifecycle
    }

    @Test(
        "Every bring-up failure over a kept suspend slot rests suspended, whatever it failed on, its failure beside it")
    func restAfterLifecycleFailureFollowsTheSaveFile() async throws {
        // One builder failure, one raw VZ error, and the restore failure itself:
        // the slot decides all three.
        let failures: [(label: String, error: any Error)] = [
            (
                "configuration build",
                ConfigurationBuilderError.storageDiskAttachFailed(
                    id: UUID(), path: "/missing.img", label: "Scratch",
                    underlying: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)))
            ),
            (
                "raw VZ validation",
                // `VZError.Code.invalidVirtualMachineConfiguration`.
                NSError(domain: "VZErrorDomain", code: 2)
            ),
            ("restore", VirtualizationError.restoreFailed(underlying: NSError(domain: "t", code: 1))),
        ]
        for failure in failures {
            let instance = VMInstanceFixture.make(lifecycle: .suspended)
            try VMInstanceFixture.writeSaveFile(for: instance)
            let rested = try await restAfterFailedBringUp(
                .guestStart(.restoringSavedState), on: instance, with: failure.error)
            #expect(rested.standing == .rests(.suspended), "\(failure.label)")
            #expect(instance.failure?.kind == .resume, "\(failure.label)")
        }
    }

    // MARK: - Failure copy

    @Test("A cold boot whose device shape cannot be recorded builds nothing")
    func coldBootRefusesAnUnrecordedShape() async throws {
        let storage = MockVMStorageService()
        let library = makeWiredLibrary(storage: storage)
        let instance = library.registerFixture(lifecycle: .stopped) {
            $0.deviceShape = Self.noSocketDevice
        }
        defer { withExtendedLifetime(library) {} }
        storage.setSaveConfigurationError(NSError(domain: "test", code: 1))

        await #expect(throws: VMLibrary.SettingsWriteFailure.self) {
            try await start(instance)
        }
        #expect(instance.configuration.deviceShape == Self.noSocketDevice)
        #expect(instance.session == nil)
    }
}
