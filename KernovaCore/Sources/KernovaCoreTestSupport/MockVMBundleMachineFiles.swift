import Foundation
import KernovaCommandModel
import Synchronization
import Testing

#if SWIFT_PACKAGE
import KernovaTestSupport
#endif

@testable import KernovaCore

/// Mock for `VMBundleMachineFileWorking` whose snapshot store records file
/// operations without touching disk. The manifest is a bundle state file,
/// seeded through ``MockVMStorageService/files``.
///
/// The suspend slot, the firmware and platform files and the in-bundle disks
/// go to a real ``VMBundleMachineFiles`` trashing through `fileSystem` and
/// writing platform files through `platform`: every predicate that asks about
/// the slot reads the file, so a removal has to happen for real.
///
/// Lock-based because production reads and writes it from `Task.detached`, so
/// calls arrive off the test's isolation.
final class MockVMBundleMachineFiles: VMBundleMachineFileWorking {
    private struct State {
        var capturedPaths: [UUID: [String]] = [:]
        var restoredSnapshotIDs: [UUID] = []
        var stagedSnapshotID: UUID?
        var stageRestoreError: (any Error)?
        var discardedIDs: [UUID] = []
        var removedDirectoryIDs: [UUID] = []
        var sweptStagingBundleURLs: [URL] = []
        var diskSizes: [UUID: VMBundleLayout.DiskSizes] = [:]
        var diskSizeReads = 0
        var snapshotSizes: [UUID: SnapshotSize] = [:]
    }

    private let state = Mutex(State())

    /// Guards the two flags below.
    private let stagingHold = NSCondition()
    nonisolated(unsafe) private var stagingIsHeld = false
    nonisolated(unsafe) private var stagingIsParked = false
    /// Fires as a staging begins, after `stagingIsParked` is set.
    private let stagingParked = AsyncGate()

    /// What every operation outside the snapshot store runs through.
    private let real: VMBundleMachineFiles

    init(
        fileSystem: MockFileSystem = MockFileSystem(),
        platform: any VMPlatformFileWriting = FakePlatformFiles()
    ) {
        real = VMBundleMachineFiles(fileSystem: fileSystem, platform: platform)
    }

    // MARK: - Seeding

    /// Seeds the figures one disk image reports; an image not seeded reads
    /// as unreadable.
    func setDiskSizes(_ sizes: VMBundleLayout.DiskSizes, for imageID: UUID) {
        state.withLock { $0.diskSizes[imageID] = sizes }
    }

    /// Seeds the size one snapshot reports; a snapshot not seeded reads as
    /// unreadable.
    func setSnapshotSize(_ size: SnapshotSize, for snapshotID: UUID) {
        state.withLock { $0.snapshotSizes[snapshotID] = size }
    }

    // MARK: - Recorded calls

    /// Bundle-relative paths passed to `captureDisks`, keyed by snapshot id.
    var capturedPaths: [UUID: [String]] { state.withLock { $0.capturedPaths } }
    var discardedIDs: [UUID] { state.withLock { $0.discardedIDs } }
    var removedDirectoryIDs: [UUID] { state.withLock { $0.removedDirectoryIDs } }
    var sweptStagingBundleURLs: [URL] { state.withLock { $0.sweptStagingBundleURLs } }

    // MARK: - VMBundleMachineFileWorking

    func prepareSnapshot(
        bundleURL: URL, snapshotID: UUID, configuration: VMConfiguration
    ) throws -> VMSnapshotCapturePlan {
        let layout = VMBundleLayout(bundleURL: bundleURL)
        return VMSnapshotCapturePlan(
            saveFileURL: layout.snapshotLayout(id: snapshotID).saveFileURL,
            relativePaths: VMBundleItems.capturedRelativePaths(for: configuration, layout: layout))
    }

    func captureDisks(bundleURL: URL, snapshotID: UUID, relativePaths: [String]) throws {
        state.withLock { $0.capturedPaths[snapshotID] = relativePaths }
    }

    func captureSuspendSlot(bundleURL: URL, snapshotID: UUID) throws {}

    /// Answers the plan for `configuration`. The saved state a warm snapshot
    /// also needs has no stand-in here — `VMBundleMachineFilesTests` covers that
    /// check against real files.
    func planRestore(
        bundleURL: URL, snapshotID: UUID, kind: VMSnapshotKind, configuration: VMConfiguration
    ) throws -> VMSnapshotRestorePlan {
        let layout = VMBundleLayout(bundleURL: bundleURL)
        return VMSnapshotRestorePlan(
            configuration: configuration,
            relativePaths: VMBundleItems.capturedRelativePaths(for: configuration, layout: layout),
            kind: kind)
    }

    /// The snapshots reverts installed, in order.
    var restoredSnapshotIDs: [UUID] { state.withLock { $0.restoredSnapshotIDs } }

    /// Fails every staging with `error`, standing in for a volume with no
    /// room for the snapshot's files.
    func setStageRestoreError(_ error: (any Error)?) {
        state.withLock { $0.stageRestoreError = error }
    }

    /// Parks every staging as it begins, standing in for the window a revert
    /// spends copying files, until ``releaseStageRestore()``.
    func holdStageRestore() {
        stagingHold.withLock { stagingIsHeld = true }
    }

    /// Waits until a staging is parked behind ``holdStageRestore()``.
    func waitUntilStagingRestore(fileID: String = #fileID, line: Int = #line) async throws {
        try await stagingParked.wait(named: "waitUntilStagingRestore()", fileID: fileID, line: line) {
            stagingHold.withLock { stagingIsParked }
        }
    }

    func releaseStageRestore() {
        stagingHold.withLock {
            stagingIsHeld = false
            stagingHold.broadcast()
        }
    }

    /// Called off the main actor, so a parked staging blocks only its own
    /// thread.
    func stageRestore(bundleURL: URL, snapshotID: UUID, plan: VMSnapshotRestorePlan) throws {
        stagingHold.withLock {
            stagingIsParked = stagingIsHeld
            stagingParked.notify()
            while stagingIsHeld { stagingHold.wait() }
            stagingIsParked = false
        }
        try state.withLock {
            if let error = $0.stageRestoreError { throw error }
            $0.stagedSnapshotID = snapshotID
        }
    }

    /// Records the revert and leaves the suspend slot as a real install does —
    /// a stand-in for a warm snapshot's saved state, none for a cold one —
    /// since every predicate that asks about the slot reads the file.
    func installRestore(bundleURL: URL, plan: VMSnapshotRestorePlan) throws {
        let layout = VMBundleLayout(bundleURL: bundleURL)
        if plan.kind == .warm {
            try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
            try Data("snapshot saved state".utf8).write(to: layout.saveFileURL)
        } else {
            try real.removeSaveFile(bundleURL: bundleURL)
        }
        state.withLock {
            if let staged = $0.stagedSnapshotID { $0.restoredSnapshotIDs.append(staged) }
            $0.stagedSnapshotID = nil
        }
    }

    func discardSnapshot(bundleURL: URL, snapshotID: UUID) throws {
        state.withLock { $0.discardedIDs.append(snapshotID) }
    }

    func removeSnapshotDirectory(bundleURL: URL, snapshotID: UUID) {
        state.withLock { $0.removedDirectoryIDs.append(snapshotID) }
    }

    func sweepRestoreStaging(bundleURL: URL) {
        state.withLock { $0.sweptStagingBundleURLs.append(bundleURL) }
    }

    func snapshotSizes(bundleURL: URL, snapshotIDs: [UUID]) -> [UUID: SnapshotSize] {
        state.withLock { state in
            Dictionary(uniqueKeysWithValues: snapshotIDs.compactMap { id in state.snapshotSizes[id].map { (id, $0) } })
        }
    }

    func diskSizes(
        bundleURL: URL, images: [UUID: DiskImageReference]
    ) -> [UUID: VMBundleLayout.DiskSizes] {
        state.withLock { state in
            state.diskSizeReads += 1
            return Dictionary(
                uniqueKeysWithValues: images.keys.map { ($0, state.diskSizes[$0] ?? VMBundleLayout.DiskSizes()) })
        }
    }

    /// How many disk size reads have taken their figures.
    var diskSizeReads: Int { state.withLock { $0.diskSizeReads } }

    func removeSaveFile(bundleURL: URL) throws {
        try real.removeSaveFile(bundleURL: bundleURL)
    }

    func spendSaveFile(bundleURL: URL) throws -> Bool {
        try real.spendSaveFile(bundleURL: bundleURL)
    }

    func reinstateSpentSaveFile(bundleURL: URL) throws {
        try real.reinstateSpentSaveFile(bundleURL: bundleURL)
    }

    func removeSpentSaveFile(bundleURL: URL) throws {
        try real.removeSpentSaveFile(bundleURL: bundleURL)
    }

    /// Creates the bundle's directory first: a fixture bundle's state files
    /// live in memory, so its directory may not be on disk until a machine
    /// file is.
    func ensureEFIVariableStore(bundleURL: URL) throws {
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        try real.ensureEFIVariableStore(bundleURL: bundleURL)
    }

    func createMacAuxiliaryStorage(bundleURL: URL, hardwareModel: Data) throws {
        try real.createMacAuxiliaryStorage(bundleURL: bundleURL, hardwareModel: hardwareModel)
    }

    func createInternalDisk(
        bundleURL: URL, id: UUID, sizeInGB: Int, diskImages: any DiskImageProviding
    ) async throws -> String {
        try await real.createInternalDisk(
            bundleURL: bundleURL, id: id, sizeInGB: sizeInGB, diskImages: diskImages)
    }

    func trashInternalDisk(bundleURL: URL, relativePath: String) throws {
        try real.trashInternalDisk(bundleURL: bundleURL, relativePath: relativePath)
    }
}
