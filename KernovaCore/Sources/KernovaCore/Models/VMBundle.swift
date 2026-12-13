import Foundation
import KernovaCommandModel
import KernovaLogging

/// One VM bundle on disk: its state files — `config.json`, `host-state.json`,
/// `Snapshots/manifest.json` and `usb-accessories.json` — with the values last
/// committed to them, and its machine files — the snapshot directories and the
/// restore staging, the suspend slot, the firmware and platform files, and the
/// in-bundle disks.
///
/// The only reader and writer of the state files, and the only writer of the
/// machine files. Built only by a ``Factory`` from a ``VMBundleRead``, so it
/// exists only for a bundle already on disk, and each value it holds is one a
/// coordinated read found or a committed write left on disk: memory never
/// holds a value disk lacks.
///
/// A commit reads the file, applies its change to what the file holds, replaces
/// the file, and only then publishes the new value; one that throws leaves the
/// value as it was. The change runs inside the coordinated write, so it must be
/// pure — no UI, no suspension, no second access to this bundle. Commits are
/// reached only through ``StateFiles``.
///
/// A machine-file operation runs its file work off the main actor, through
/// ``VMBundleMachineFileWorking``. Every one that changes the bundle is
/// reached only through ``MachineFiles``.
@MainActor
@Observable
package final class VMBundle {
    nonisolated fileprivate static let logger = KernovaLogger(subsystem: "app.kernova", category: "VMBundle")

    /// Where the bundle is, which ``relocate(to:)`` follows.
    private var files: VMBundleFiles
    @ObservationIgnored private let fileWorker: any VMBundleMachineFileWorking
    @ObservationIgnored fileprivate let configurationPolicy: VMLibraryConfigurationPolicy

    /// The bundle directory as its volume identifies it, taken when the
    /// library read it; `nil` when the read found nothing there by then.
    ///
    /// What the library recognises the bundle by in a listing: a Finder rename
    /// or a move within the volume keeps it, so the VM follows its bundle
    /// there (``relocate(to:)``); a bundle that leaves the VMs directory takes
    /// it along, so the VM leaves the library.
    let identity: VMBundleIdentity?

    var url: URL { files.url }

    #if DEBUG
    /// What this bundle's files are read and written through.
    ///
    /// Test-only seam: a test registering a fixture VM with a library points
    /// the fixture's in-memory files at the library's storage through it.
    var fileAccessForTesting: any VMBundleFileAccessing { files.accessForTesting }
    #endif

    private(set) var configuration: VMConfiguration {
        didSet {
            guard configuration.name != oldValue.name || configuration.createdAt != oldValue.createdAt else { return }
            configurationPolicy.namingInputsMoved()
        }
    }
    /// When the bundle was put in the directory holding it, as its last read
    /// found it (``VMBundleFileAccessing/dateAdded(ofBundleAt:)``).
    private(set) var dateAdded: Date? {
        didSet { configurationPolicy.namingInputsMoved() }
    }
    private(set) var hostState: VMHostState
    private(set) var snapshotManifest: VMSnapshotManifest
    private(set) var usbPairings: USBAccessoryPairingSet
    /// Every file of the bundle the last read of it refused, in the order it
    /// met them — published by each read, ``refresh()``,
    /// ``publish(_:takenAt:)`` and ``rereadUnreadableFiles()``, so a file
    /// repaired or edited on disk leaves the list at the next one.
    private(set) var unreadableFiles: [UnreadableConfigFile]

    fileprivate init(
        _ read: VMBundleRead, identity: VMBundleIdentity?, machineFiles: any VMBundleMachineFileWorking,
        configurationPolicy: VMLibraryConfigurationPolicy
    ) {
        files = read.files.bound(toFileNumber: identity?.fileNumber)
        self.identity = identity
        fileWorker = machineFiles
        self.configurationPolicy = configurationPolicy
        configuration = read.configuration
        dateAdded = read.dateAdded
        hostState = read.hostState
        snapshotManifest = read.snapshotManifest
        usbPairings = read.usbPairings
        unreadableFiles = read.unreadableFiles
    }

    /// What builds every ``VMBundle``, holding the machine-file work they share
    /// and the configuration policy every configuration commit answers to,
    /// where nothing else can reach them.
    ///
    /// Its one other operation is the launch reclaim of restore staging, which
    /// runs before any bundle is built.
    struct Factory: Sendable {
        private let machineFiles: any VMBundleMachineFileWorking
        private let configurationPolicy: VMLibraryConfigurationPolicy

        init(
            machineFiles: any VMBundleMachineFileWorking,
            configurationPolicy: VMLibraryConfigurationPolicy
        ) {
            self.machineFiles = machineFiles
            self.configurationPolicy = configurationPolicy
        }

        /// The bundle `read` found, which is the directory `identity` names.
        @MainActor
        func make(_ read: VMBundleRead, identity: VMBundleIdentity?) -> VMBundle {
            VMBundle(read, identity: identity, machineFiles: machineFiles, configurationPolicy: configurationPolicy)
        }

        /// Removes what an interrupted revert or resume left in each of
        /// `bundles` — a revert's staging directory and a spent suspend slot —
        /// holding the bundle's run lock while it does, and skips a bundle
        /// whose lock another copy of Kernova holds, which keeps both: that
        /// copy may be staging a revert there, or resuming from its spent slot.
        ///
        /// Blocks on the filesystem. Only for bundles no ``VMBundle`` of this
        /// run holds yet, so no revert or resume of this copy's can be working
        /// there.
        func reclaimInterruptedWork(in bundles: [VMBundleFiles]) {
            for bundle in bundles {
                let bundleURL = bundle.url
                let holder: (any VMBundleLockHolder)?
                do {
                    holder = try bundle.lockRun()
                } catch {
                    VMBundle.logger.log(
                        .warning,
                        "Could not lock '\(bundleURL.lastPathComponent, privacy: .public)' to reclaim its revert staging and spent suspend slot: \(error.localizedDescription, privacy: .public)"
                    )
                    continue
                }
                guard let holder else {
                    VMBundle.logger.log(
                        .notice,
                        "Left the revert staging and spent suspend slot of '\(bundleURL.lastPathComponent, privacy: .public)' in place: another copy of Kernova holds it"
                    )
                    continue
                }
                withExtendedLifetime(holder) {
                    machineFiles.sweepRestoreStaging(bundleURL: bundleURL)
                    do {
                        try machineFiles.removeSpentSaveFile(bundleURL: bundleURL)
                    } catch {
                        VMBundle.logger.log(
                            .warning,
                            "Failed to remove the spent suspend slot in '\(bundleURL.lastPathComponent, privacy: .public)': \(error.localizedDescription, privacy: .public)"
                        )
                    }
                }
            }
        }
    }

    /// Whether `identity` names this bundle's directory; `nil` names none.
    func isBundle(identifiedAs identity: VMBundleIdentity?) -> Bool {
        guard let identity, let own = self.identity else { return false }
        return identity == own
    }

    /// Follows the bundle to `url`, where a listing found the directory
    /// ``identity`` names: a rename or a move within its volume, which leaves
    /// every file in it as it was, so every value held stays one disk holds.
    func relocate(to url: URL) {
        files = files.relocated(to: url)
    }

    /// Whether the directory at ``url`` is the one the bundle was read from,
    /// which every commit addresses (``VMBundleFiles/bound(toFileNumber:)``):
    /// `false` once it was replaced or moved away and no listing has followed
    /// it yet.
    var isAtItsPath: Bool { files.isAtItsPath }

    // MARK: - Run lock

    /// Takes the cross-copy run lock on this bundle's directory without
    /// waiting, or — when another copy of Kernova holds it — answers a watch
    /// that calls `released`, on any thread, each time a lock on the
    /// directory is let go.
    ///
    /// The watch is armed before the attempt that found the lock held, so
    /// that copy letting go after the attempt is seen.
    ///
    /// - Throws: why the directory could not be opened, for the lock or for
    ///   the watch.
    func lockRun(watching released: @escaping @Sendable () -> Void) throws -> VMBundleRunLockAttempt {
        if let holder = try files.lockRun() { return .taken(VMBundleRunLock(holder: holder)) }
        let watch = try files.watchLockReleases(released)
        if let holder = try files.lockRun() { return .taken(VMBundleRunLock(holder: holder)) }
        return .heldElsewhere(VMBundleRunLockWatch(watch: watch))
    }

    /// Whether another copy of Kernova holds this bundle's run lock
    /// (``VMBundleFiles/isRunLockedElsewhere()``).
    func isRunLockedElsewhere() -> Bool {
        files.isRunLockedElsewhere()
    }

    /// A watch that calls `released`, on any thread, each time a lock on this
    /// bundle's directory is let go, when another copy of Kernova holds its
    /// run lock — armed before the look that found the lock held, so that
    /// copy letting go after the look is seen; `nil` when no copy holds it.
    ///
    /// A directory that cannot be opened to be watched reads as not held,
    /// as ``VMBundleFiles/isRunLockedElsewhere()`` reads one it cannot open.
    func watchOtherCopysHold(_ released: @escaping @Sendable () -> Void) -> VMBundleRunLockWatch? {
        guard files.isRunLockedElsewhere(), let watch = try? files.watchLockReleases(released),
            files.isRunLockedElsewhere()
        else { return nil }
        return VMBundleRunLockWatch(watch: watch)
    }

    /// Reads the state files in one coordinated read and publishes what they
    /// hold — for a bundle another copy of Kernova may have written while
    /// this copy held no run lock.
    ///
    /// Answers the files the read left in place, publishing them as
    /// ``unreadableFiles``. Throws when ``VMBundleFiles/read()`` does,
    /// publishing no state file's value and every file a read refuses as
    /// ``unreadableFiles``.
    @discardableResult
    func refresh() throws(UnreadableConfigFile) -> [UnreadableConfigFile] {
        let read: VMBundleRead
        do throws(UnreadableConfigFile) {
            read = try files.read()
        } catch {
            // The refusal names the first file alone; the list names each.
            rereadUnreadableFiles()
            throw error
        }
        publish(read)
        return read.unreadableFiles
    }

    /// Reads which of the bundle's files a read refuses
    /// (``VMBundleFiles/unreadableFiles()``), publishing that list as
    /// ``unreadableFiles`` and no state file's value.
    @discardableResult
    func rereadUnreadableFiles() -> [UnreadableConfigFile] {
        publishUnreadable(files.unreadableFiles())
        return unreadableFiles
    }

    /// How many reads and commits this bundle has published.
    @ObservationIgnored private var publications = 0

    /// Where this bundle's published state stood when a read of its files
    /// began off the main actor (``publish(_:takenAt:)``).
    struct ReadTicket {
        fileprivate let bundle: ObjectIdentifier
        fileprivate let publications: Int
    }

    /// A ticket for a read of this bundle's files that begins now.
    func readTicket() -> ReadTicket {
        ReadTicket(bundle: ObjectIdentifier(self), publications: publications)
    }

    /// Publishes what `survey` found — a read of this bundle's files begun
    /// at `ticket` — as ``refresh()`` publishes its read, answering whether it
    /// did.
    ///
    /// Publishes nothing once this bundle has published a read or a commit
    /// since `ticket`: that one may have seen the files after this read did,
    /// and memory never goes back to a value this copy has moved past.
    func publish(_ survey: VMBundleFiles.Survey, takenAt ticket: ReadTicket) -> Bool {
        guard ticket.bundle == ObjectIdentifier(self), ticket.publications == publications else { return false }
        switch survey {
        case .read(let read): publish(read)
        case .refused(_, let unreadable, _): publishUnreadable(unreadable)
        }
        return true
    }

    private func publish(_ read: VMBundleRead) {
        for unreadable in read.unreadableFiles {
            Self.logger.log(
                .warning,
                "Re-read '\(read.configuration.name, privacy: .public)', leaving a file it can\u{2019}t read in place: \(unreadable.statement, privacy: .public)"
            )
        }
        publications += 1
        publish(read.configuration, to: \.configuration)
        publish(read.dateAdded, to: \.dateAdded)
        publish(read.hostState, to: \.hostState)
        publish(read.snapshotManifest, to: \.snapshotManifest)
        publish(read.usbPairings, to: \.usbPairings)
        publish(read.unreadableFiles, to: \.unreadableFiles)
    }

    private func publishUnreadable(_ unreadable: [UnreadableConfigFile]) {
        publications += 1
        publish(unreadable, to: \.unreadableFiles)
    }

    /// Sets a committed value only when it moved, so a no-op write wakes no
    /// observer.
    private func publish<Value: Equatable>(
        _ value: Value, to keyPath: ReferenceWritableKeyPath<VMBundle, Value>
    ) {
        guard self[keyPath: keyPath] != value else { return }
        self[keyPath: keyPath] = value
    }

    // MARK: - State files

    /// What ``VMBundleFiles/update(_:_:holdingRunLock:_:)`` asks for, so only a bundle's
    /// own commits — reached only through a permit — write a bundle a
    /// ``VMBundle`` holds: the initializer is `fileprivate`, which
    /// `@testable import` does not open.
    struct CommitKey {
        fileprivate init() {}
    }

    /// Commits `change` to `file` (``VMBundleFiles/update(_:_:holdingRunLock:_:)``)
    /// and publishes what the file now holds to `keyPath`.
    fileprivate func commit<Value>(
        _ file: VMBundleStateFile<Value>, to keyPath: ReferenceWritableKeyPath<VMBundle, Value>,
        holdingRunLock: Bool, _ change: (inout Value) throws -> Void
    ) throws {
        let committed = try files.update(file, CommitKey(), holdingRunLock: holdingRunLock, change)
        publications += 1
        publish(committed, to: keyPath)
    }

    fileprivate func createSnapshotConfiguration(
        _ configuration: VMConfiguration, id: UUID, holdingRunLock: Bool
    ) throws {
        try files.createSnapshotConfiguration(
            configuration, id: id, CommitKey(), holdingRunLock: holdingRunLock)
    }

    // MARK: - Machine files

    fileprivate func offMainActor<T: Sendable>(
        _ work: @escaping @Sendable (any VMBundleMachineFileWorking, URL) throws -> T
    ) async throws -> T {
        let fileWorker = fileWorker
        let url = url
        return try await Task.detached { try work(fileWorker, url) }.value
    }

    fileprivate func offMainActorInfallibly<T: Sendable>(
        _ work: @escaping @Sendable (any VMBundleMachineFileWorking, URL) -> T
    ) async -> T {
        let fileWorker = fileWorker
        let url = url
        return await Task.detached { work(fileWorker, url) }.value
    }

    /// What the `MachineIdentifier` file held when first asked, or what
    /// ``MachineFiles/createMacPlatformFiles(hardwareModel:)`` left in it since;
    /// the outer optional separates "not read yet" from "read, and there is no
    /// file".
    @ObservationIgnored private var machineIdentifierFileRead: Data??

    /// The bundle's `MachineIdentifier` file, `nil` while it holds none.
    ///
    /// Read off disk once; the write that creates the file publishes what it
    /// wrote here, so a read made before an install never outlives it.
    var machineIdentifierFile: Data? {
        access(keyPath: \.machineIdentifierFile)
        if let read = machineIdentifierFileRead { return read }
        let fromFile = try? Data(contentsOf: VMBundleLayout(bundleURL: url).machineIdentifierURL)
        machineIdentifierFileRead = .some(fromFile)
        return fromFile
    }

    fileprivate func publishMachineIdentifierFile(_ data: Data) {
        guard machineIdentifierFileRead != .some(data) else { return }
        withMutation(keyPath: \.machineIdentifierFile) { machineIdentifierFileRead = .some(data) }
    }

    /// The size of each snapshot `ids` names; one whose size can't be read
    /// has no entry.
    func snapshotSizes(of ids: [UUID]) async -> [UUID: SnapshotSize] {
        guard !ids.isEmpty else { return [:] }
        return await offMainActorInfallibly { $0.snapshotSizes(bundleURL: $1, snapshotIDs: ids) }
    }

    /// The footprint and capacity of each image in `images`, keyed as given,
    /// read off the main actor; every key has an entry, whose figures are
    /// `nil` where its file can't be read.
    func diskSizes(
        of images: [UUID: DiskImageReference]
    ) async -> [UUID: VMBundleLayout.DiskSizes] {
        guard !images.isEmpty else { return [:] }
        return await offMainActorInfallibly { $0.diskSizes(bundleURL: $1, images: images) }
    }
}

/// Runs `write`, given whether `owner`'s copy of Kernova holds the run lock
/// — the one case a refusal can be about another copy — and records a hold it
/// was refused for.
///
/// The hold's discovery is logged where it is recorded, and the refusal by
/// whoever reports it.
@MainActor
private func recordingOtherCopyHold<T>(
    on owner: VMInstance, _ write: (_ holdingRunLock: Bool) throws -> T
) throws -> T {
    let activity = owner.activity
    do {
        return try write(activity.holdsRunLock)
    } catch let refused as VMAdmissionRefusal where refused.refusal == .heldByAnotherCopy {
        activity.recordOtherCopyHold(heldElsewhere: true)
        throw refused
    }
}

extension VMBundle {
    /// One VM's state-file commits — reachable only as ``VMEditPermit/bundle``,
    /// so every write holds a permit admission minted, on that VM's own bundle.
    ///
    /// Every commit is refused, leaving its file as it was, when it moves a
    /// field its permit's authority may not write
    /// (``VMStateFieldRefusal``): what a write changes is checked against
    /// what the file holds, never trusted from the caller.
    ///
    /// Every call commits to the bundle the VM lives in at that moment, as
    /// ``MachineFiles`` does.
    ///
    /// A commit made while this copy holds no run lock is refused, leaving its
    /// file as it was, with ``VMAdmission/Refusal/heldByAnotherCopy`` when
    /// another copy of Kernova holds the bundle, and the VM records that hold.
    @MainActor
    struct StateFiles: ~Copyable, Sendable {
        private let owner: VMInstance
        private let authority: VMEditPermit.Authority

        // swiffery:ignore:parameters key - an access token: its type admits the caller
        /// `key` is what only ``VMEditPermit`` mints, over its own VM.
        init(
            of owner: VMInstance, authority: VMEditPermit.Authority,
            _ key: VMEditPermit.StateFilesKey
        ) {
            self.owner = owner
            self.authority = authority
        }

        private var bundle: VMBundle { owner.bundle }

        /// Commits `change` to `config.json`, refused by the field check and
        /// then by the bundle's ``VMLibraryConfigurationPolicy`` inside the write,
        /// and carried to that policy once it moved what memory holds.
        func commitConfiguration(_ change: (inout VMConfiguration) throws -> Void) throws {
            let bundle = bundle
            let policy = bundle.configurationPolicy
            let old = bundle.configuration
            try commit(.configuration, to: \.configuration) { config in
                let onDisk = config
                try change(&config)
                guard config != onDisk else { return }
                try requireWritable(VMConfiguration.fieldClasses, from: onDisk, to: config)
                if let refusal = policy.refusal(
                    on: owner, movingFrom: onDisk, to: config, under: authority)
                {
                    throw refusal
                }
            }
            let new = bundle.configuration
            if new != old {
                policy.committed(on: owner, from: old, to: new, under: authority)
            }
        }

        func commitHostState(_ change: (inout VMHostState) throws -> Void) throws {
            try commit(.hostState, to: \.hostState) { hostState in
                let onDisk = hostState
                try change(&hostState)
                try requireWritable(VMHostState.fieldClasses, from: onDisk, to: hostState)
            }
        }

        func commitSnapshotManifest(_ change: (inout VMSnapshotManifest) throws -> Void) throws {
            try commit(.snapshotManifest, to: \.snapshotManifest) { manifest in
                let onDisk = manifest
                try change(&manifest)
                try requireWritable(VMSnapshotManifest.fieldClasses, from: onDisk, to: manifest)
            }
        }

        func commitUSBPairings(_ change: (inout USBAccessoryPairingSet) throws -> Void) throws {
            try commit(.usbPairings, to: \.usbPairings) { pairings in
                let onDisk = pairings
                try change(&pairings)
                try requireWritable(USBAccessoryPairingSet.fieldClasses, from: onDisk, to: pairings)
            }
        }

        /// Commits `change` to `file` on the VM's bundle, refused as another
        /// copy's hold unless this copy holds the run lock — the one case the
        /// answer can be about another copy — and records a hold it was
        /// refused for.
        private func commit<Value>(
            _ file: VMBundleStateFile<Value>, to keyPath: ReferenceWritableKeyPath<VMBundle, Value>,
            _ change: (inout Value) throws -> Void
        ) throws {
            try recordingOtherCopyHold(on: owner) { holdsRunLock in
                try bundle.commit(file, to: keyPath, holdingRunLock: holdsRunLock, change)
            }
        }

        private func requireWritable<Root>(
            _ classification: VMStateFieldClasses<Root>, from old: Root, to new: Root
        ) throws {
            let refused = classification.refused(from: old, to: new, by: authority)
            guard refused.isEmpty else { throw VMStateFieldRefusal(fields: refused) }
        }
    }

    /// One VM's machine-file operations — reachable only as
    /// ``VMOperationContext/bundle``, so only an operation holding the VM runs
    /// them, and only on that VM's own bundle.
    ///
    /// Every call acts on the bundle the VM lives in at that moment, so a
    /// bundle moved in Finder mid-operation is followed to where it now is.
    ///
    /// Non-copyable, and held inside the context, so it cannot outlive the
    /// operation either.
    @MainActor
    package struct MachineFiles: ~Copyable, Sendable {
        private let owner: VMInstance

        // swiffery:ignore:parameters key - an access token: its type admits the caller
        /// `key` is what only ``VMOperationContext`` mints, over its own VM.
        init(of owner: VMInstance, _ key: VMOperationContext.MachineFilesKey) {
            self.owner = owner
        }

        private var bundle: VMBundle { owner.bundle }

        /// Where the bundle lives — the directory a configuration build for
        /// this operation reads the disks and the firmware and platform files
        /// from.
        package var url: URL { bundle.url }

        // MARK: Suspend slot

        /// Where the suspend slot lives — the URL VZ writes a save into and
        /// restores one from.
        package var saveFileURL: URL { VMBundleLayout(bundleURL: bundle.url).saveFileURL }

        /// Whether the bundle holds a suspend slot.
        package var hasSaveFile: Bool { VMBundleLayout(bundleURL: bundle.url).hasSaveFile }

        /// Removes the suspend slot, if the bundle holds one.
        ///
        /// Synchronous so a caller resting the VM can do both in one step. A
        /// removal the file system turned down leaves the slot in place and
        /// logs it; the caller reads ``hasSaveFile`` to learn which happened.
        package func removeSaveFile() {
            bundle.removeSaveFileLoggingRefusal()
        }

        /// Moves the suspend slot to the spent path, answering whether the
        /// bundle held one (``VMBundleMachineFileWorking/spendSaveFile(bundleURL:)``).
        func spendSaveFile() throws -> Bool {
            try bundle.spendSaveFile()
        }

        /// Moves the spent suspend slot back to the slot path. A move the file
        /// system turned down loses the suspended session and logs it; the
        /// launch pass reclaims the spent file.
        func reinstateSpentSaveFile() {
            bundle.reinstateSpentSaveFileLoggingRefusal()
        }

        /// Removes the spent suspend slot. A removal the file system turned
        /// down leaves it for the launch pass and logs it.
        func removeSpentSaveFile() {
            bundle.removeSpentSaveFileLoggingRefusal()
        }

        // MARK: Snapshots

        /// Creates snapshot `id`'s directory and writes the `config.json` that
        /// records `configuration`, answering where its saved state goes and
        /// which bundle files it copies.
        ///
        /// Refused, leaving no file in the directory, with
        /// ``VMAdmission/Refusal/heldByAnotherCopy`` while another copy of
        /// Kernova holds the bundle and this copy holds no run lock; the VM
        /// records that hold.
        package func prepareSnapshot(
            _ id: UUID, configuration: VMConfiguration
        ) async throws -> VMSnapshotCapturePlan {
            let plan = try await bundle.offMainActor {
                try $0.prepareSnapshot(bundleURL: $1, snapshotID: id, configuration: configuration)
            }
            try recordingOtherCopyHold(on: owner) { holdsRunLock in
                try bundle.createSnapshotConfiguration(
                    configuration, id: id, holdingRunLock: holdsRunLock)
            }
            return plan
        }

        /// Clones `relativePaths` into snapshot `id`'s directory.
        package func captureDisks(intoSnapshot id: UUID, relativePaths: [String]) async throws {
            try await bundle.offMainActor {
                try $0.captureDisks(bundleURL: $1, snapshotID: id, relativePaths: relativePaths)
            }
        }

        /// Clones the suspend slot into snapshot `id`'s own saved state,
        /// leaving the slot in place.
        package func captureSuspendSlot(intoSnapshot id: UUID) async throws {
            try await bundle.offMainActor { try $0.captureSuspendSlot(bundleURL: $1, snapshotID: id) }
        }

        /// Removes snapshot `id`'s directory outright — a capture that failed
        /// partway, or one no manifest lists.
        package func removeSnapshotDirectory(_ id: UUID) async {
            await bundle.offMainActorInfallibly {
                $0.removeSnapshotDirectory(bundleURL: $1, snapshotID: id)
            }
        }

        /// Moves snapshot `id`'s directory to the Trash.
        func discardSnapshot(_ id: UUID) async throws {
            try await bundle.offMainActor { try $0.discardSnapshot(bundleURL: $1, snapshotID: id) }
        }

        // MARK: Restore

        /// What `snapshot` holds, checked complete; touches nothing in the
        /// bundle.
        ///
        /// Throws ``VMSnapshotError/configurationUnreadable(_:)`` when the
        /// snapshot's `config.json` does not read.
        package func planRestore(from snapshot: VMSnapshot) async throws -> VMSnapshotRestorePlan {
            let files = bundle.files
            let fileWorker = bundle.fileWorker
            let url = bundle.url
            let id = snapshot.id
            let kind = snapshot.kind
            let owner = UnreadableConfigFile.Owner.snapshot(
                vm: bundle.configuration.name, snapshot: snapshot.name)
            return try await Task.detached { () throws -> VMSnapshotRestorePlan in
                let configuration: VMConfiguration
                do throws(UnreadableConfigFile) {
                    configuration = try files.snapshotConfiguration(id: id, owner: owner)
                } catch {
                    throw VMSnapshotError.configurationUnreadable(error)
                }
                return try fileWorker.planRestore(
                    bundleURL: url, snapshotID: id, kind: kind, configuration: configuration)
            }.value
        }

        /// Clones what `plan` restores from snapshot `id` into the restore
        /// staging directory; touches nothing else in the bundle.
        package func stageRestore(fromSnapshot id: UUID, plan: VMSnapshotRestorePlan) async throws {
            try await bundle.offMainActor {
                try $0.stageRestore(bundleURL: $1, snapshotID: id, plan: plan)
            }
        }

        /// Swaps the staged files into the bundle and removes the staging
        /// directory.
        package func installRestore(_ plan: VMSnapshotRestorePlan) async throws {
            try await bundle.offMainActor { try $0.installRestore(bundleURL: $1, plan: plan) }
        }

        /// Removes the restore staging directory, if the bundle holds one.
        package func discardRestoreStaging() async {
            await bundle.offMainActorInfallibly { $0.sweepRestoreStaging(bundleURL: $1) }
        }

        // MARK: In-bundle disks

        /// Writes a new disk image of `sizeInGB` through `diskImages` at the
        /// in-bundle path `id` names, answering that path relative to the
        /// bundle.
        func createInternalDisk(
            id: UUID, sizeInGB: Int, using diskImages: any DiskImageProviding
        ) async throws -> String {
            try await bundle.createInternalDisk(id: id, sizeInGB: sizeInGB, using: diskImages)
        }

        /// Moves the in-bundle disk at `relativePath` to the Trash.
        func trashInternalDisk(atRelativePath relativePath: String) async throws {
            try await bundle.offMainActor {
                try $0.trashInternalDisk(bundleURL: $1, relativePath: relativePath)
            }
        }

        // MARK: Firmware and platform

        /// Creates the EFI variable store an EFI boot reads, unless the bundle
        /// already holds one.
        package func ensureEFIVariableStore() async throws {
            try await bundle.offMainActor { try $0.ensureEFIVariableStore(bundleURL: $1) }
        }

        /// Writes the macOS platform files an install of `hardwareModel` boots
        /// from, answering the machine identifier the bundle now holds.
        package func createMacPlatformFiles(hardwareModel: Data) async throws -> Data {
            let bundle = bundle
            let machineIdentifier = try await bundle.offMainActor {
                try $0.createMacPlatformFiles(bundleURL: $1, hardwareModel: hardwareModel)
            }
            bundle.publishMachineIdentifierFile(machineIdentifier)
            return machineIdentifier
        }
    }

    fileprivate func createInternalDisk(
        id: UUID, sizeInGB: Int, using diskImages: any DiskImageProviding
    ) async throws -> String {
        let fileWorker = fileWorker
        let url = url
        return try await Task.detached {
            try await fileWorker.createInternalDisk(
                bundleURL: url, id: id, sizeInGB: sizeInGB, diskImages: diskImages)
        }.value
    }

    fileprivate func spendSaveFile() throws -> Bool {
        try fileWorker.spendSaveFile(bundleURL: url)
    }

    fileprivate func reinstateSpentSaveFileLoggingRefusal() {
        do {
            try fileWorker.reinstateSpentSaveFile(bundleURL: url)
        } catch {
            Self.logger.log(
                .error,
                "Failed to put back the suspend slot of '\(self.configuration.name, privacy: .public)', losing its suspended session: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    fileprivate func removeSpentSaveFileLoggingRefusal() {
        do {
            try fileWorker.removeSpentSaveFile(bundleURL: url)
        } catch {
            Self.logger.log(
                .warning,
                "Failed to remove the spent suspend slot of '\(self.configuration.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    fileprivate func removeSaveFileLoggingRefusal() {
        do {
            try fileWorker.removeSaveFile(bundleURL: url)
        } catch {
            Self.logger.log(
                .warning,
                "Failed to remove the save file of '\(self.configuration.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
        }
    }
}

/// The cross-copy run lock on one bundle directory, held from its acquire
/// until it is dropped.
///
/// Minted only by ``VMBundle/lockRun(watching:)``, and non-copyable, so its
/// one holder — the ``VMActivity`` of the VM whose bundle it locks — is the
/// only thing that releases it. It locks the directory, which a rename keeps,
/// so the lock holds wherever ``VMBundle/relocate(to:)`` follows the bundle
/// while the VM runs.
struct VMBundleRunLock: ~Copyable, Sendable {
    private let holder: any VMBundleLockHolder

    fileprivate init(holder: any VMBundleLockHolder) {
        self.holder = holder
    }
}

/// A watch on another copy of Kernova's hold of one bundle's run lock, armed
/// before the look that found the lock held and disarmed when it is dropped.
///
/// Minted only by ``VMBundle/lockRun(watching:)`` and
/// ``VMBundle/watchOtherCopysHold(_:)``, and non-copyable, so its one holder
/// is the ``VMActivity`` that records the hold. It rides the directory, as
/// the run lock does.
struct VMBundleRunLockWatch: ~Copyable, Sendable {
    private let watch: any VMBundleLockReleaseWatch

    fileprivate init(watch: any VMBundleLockReleaseWatch) {
        self.watch = watch
    }
}

/// What ``VMBundle/lockRun(watching:)`` found.
enum VMBundleRunLockAttempt: ~Copyable {
    /// This copy took the lock.
    case taken(VMBundleRunLock)
    /// Another copy holds it, watched for letting go.
    case heldElsewhere(VMBundleRunLockWatch)
}
