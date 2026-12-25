import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// A VM bundle's four state files, read and committed through ``VMBundle``
/// against real files: what memory holds after a write lands or fails, what a
/// write does to a field another process changed, and what each file's coding
/// preserves.
@Suite("VMBundle Tests", .caseScoped)
@MainActor
struct VMBundleTests {
    // MARK: - Fixtures

    /// One of the four files, for the tests that hold for each.
    enum StateFile: String, CaseIterable, CustomTestStringConvertible {
        case configuration
        case hostState
        case snapshotManifest
        case usbPairings

        var testDescription: String { rawValue }
    }

    /// A real bundle directory holding `configuration`'s `config.json`.
    private func withBundle(
        _ configuration: VMConfiguration = VMConfiguration(
            name: "Bundle VM",
            guestOS: .linux,
            bootMode: .efi,
            cpuCount: VMGuestOS.linux.hostCPUCount,
            memorySizeInGB: VMGuestOS.linux.hostMemorySize),
        _ body: (URL) throws -> Void
    ) throws {
        let url = scratch.url.appendingPathComponent("kernova-bundle.kernova", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try VMStagedBundle.fixtureForTesting(at: url, access: CoordinatedBundleFileAccess()).writeInitial(configuration)
        try body(url)
    }

    private let scratch = TestScratchDirectory(prefix: "VMBundleTests")

    /// Records what a machine-file operation trashes, so nothing reaches the
    /// user's own Trash.
    private let fileSystem = MockFileSystem()

    /// A bundle over `read` whose machine files go through the real file work,
    /// trashing through ``fileSystem``.
    private func makeBundle(_ read: VMBundleRead) -> VMBundle {
        VMBundle.Factory(machineFiles: VMBundleMachineFiles(fileSystem: fileSystem, platform: FakePlatformFiles()))
            .make(read, identity: nil)
    }

    /// The bundle's files through `access`, the production access by default.
    private func files(
        _ url: URL, _ access: any VMBundleFileAccessing = CoordinatedBundleFileAccess()
    ) -> VMBundleFiles {
        VMBundleFiles(url: url, access: access)
    }

    /// A writer to the bundle's files that no permit governs, as another
    /// process's is.
    private func writer(
        _ url: URL, _ access: any VMBundleFileAccessing = CoordinatedBundleFileAccess()
    ) -> VMStagedBundle {
        VMStagedBundle.fixtureForTesting(at: url, access: access)
    }

    /// What the bundle's files hold now, read the way the library reads them.
    private func onDisk(_ url: URL) throws -> VMBundleRead {
        try files(url).read()
    }

    /// A VM over the bundle at `url`, read through `access` and registered with
    /// a library — the only writer of a configuration.
    private func makeVM(at url: URL, access: any VMBundleFileAccessing) throws -> (VMLibrary, VMInstance) {
        let library = makeWiredLibrary(
            machineFiles: VMBundleMachineFiles(fileSystem: fileSystem, platform: FakePlatformFiles()))
        let instance = library.admitForTesting(
            try files(url, access).read(), placedAt: .stopped, preferences: makeTestPreferences())
        library.wireHooks(for: instance)
        return (library, instance)
    }

    // MARK: - What a Copy of the Bundle Carries

    /// Start at launch runs a guest with no user action, and passthrough
    /// hands a guest everything copied on this Mac, so a bundle put in the
    /// VMs folder from elsewhere must bring neither.
    @Test("A copy of a bundle's directory carries neither start at launch nor clipboard passthrough")
    func copyOfTheDirectoryCarriesNoLocalHostState() throws {
        try withBundle { url in
            try writer(url).update(.hostState) {
                $0.startsAutomaticallyOnLaunch = true
                $0.clipboardSharingEnabled = true
                $0.clipboardPassthroughEnabled = true
            }
            let copy = scratch.url.appendingPathComponent("copied-in.kernova", isDirectory: true)
            try FileManager.default.copyItem(at: url, to: copy)

            let carried = try onDisk(copy).hostState
            #expect(!carried.startsAutomaticallyOnLaunch)
            #expect(!carried.clipboardPassthroughEnabled)
            // What `host-state.json` records goes with the files.
            #expect(carried.clipboardSharingEnabled)
        }
    }

    /// The library follows a VM's bundle through a rename, so what this Mac
    /// keeps for it has to as well.
    @Test("A renamed bundle keeps start at launch and clipboard passthrough")
    func renamedBundleKeepsLocalHostState() throws {
        try withBundle { url in
            try writer(url).update(.hostState) {
                $0.startsAutomaticallyOnLaunch = true
                $0.clipboardSharingEnabled = true
                $0.clipboardPassthroughEnabled = true
            }
            let renamed = scratch.url.appendingPathComponent("renamed.kernova", isDirectory: true)
            try FileManager.default.moveItem(at: url, to: renamed)

            let kept = try onDisk(renamed).hostState
            #expect(kept.startsAutomaticallyOnLaunch)
            #expect(kept.clipboardPassthroughEnabled)
        }
    }

    private func pairing(_ key: String) -> USBAccessoryPairing {
        USBAccessoryPairing(
            key: key, form: .serialNumber, displayName: "Drive \(key)", receptacleLabel: nil,
            pairedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// A listed snapshot whose own configuration this bundle does not hold,
    /// as one reads back.
    private func snapshot(_ name: String) -> VMSnapshot {
        VMSnapshot(
            VMSnapshotRecord(name: name, createdAt: Date(timeIntervalSince1970: 1_700_000_000)),
            network: nil, diskImages: nil)
    }

    /// Commits this test's own change to `file` through the VM, answering
    /// whether it landed.
    private func commitOwnChange(to file: StateFile, of instance: VMInstance, in library: VMLibrary)
        -> Bool
    {
        let bundle = instance.bundle
        switch file {
        case .configuration:
            return (try? library.updateConfiguration(of: instance, as: .rename) { $0.name = "Mine" })?
                .landed == true
        case .hostState:
            return (try? bundle.commitHostState { $0.displayPreference = .popOut }) != nil
        case .snapshotManifest:
            return (try? bundle.commitSnapshotManifest { try $0.insert(snapshot("Mine"), named: "Mine") }) != nil
        case .usbPairings:
            return (try? bundle.commitUSBPairings { $0.upsert(pairing("mine")) }) != nil
        }
    }

    private func holdsOwnChange(_ file: StateFile, _ read: VMBundleRead) -> Bool {
        switch file {
        case .configuration: read.configuration.name == "Mine"
        case .hostState: read.hostState.displayPreference == .popOut
        case .snapshotManifest: read.snapshotManifest.snapshots.contains { $0.name == "Mine" }
        case .usbPairings: read.usbPairings.pairing(forKey: "mine") != nil
        }
    }

    /// Another process's change to `file`, made straight to disk.
    private func changeOnDisk(_ file: StateFile, at url: URL) throws {
        let other = writer(url)
        switch file {
        case .configuration: try other.update(.configuration) { $0.memorySizeInGB = .gibibytes(12) }
        case .hostState: try other.update(.hostState) { $0.startsAutomaticallyOnLaunch = true }
        case .snapshotManifest:
            try other.update(.snapshotManifest) { try $0.insert(snapshot("Theirs"), named: "Theirs") }
        case .usbPairings: try other.update(.usbPairings) { $0.upsert(pairing("theirs")) }
        }
    }

    private func holdsOtherChange(_ file: StateFile, _ read: VMBundleRead) -> Bool {
        switch file {
        case .configuration: read.configuration.memorySizeInGB == .gibibytes(12)
        case .hostState: read.hostState.startsAutomaticallyOnLaunch
        case .snapshotManifest: read.snapshotManifest.snapshots.contains { $0.name == "Theirs" }
        case .usbPairings: read.usbPairings.pairing(forKey: "theirs") != nil
        }
    }

    /// Whether what `bundle` holds for `file` is what `read` found on disk.
    private func memoryMatchesDisk(_ file: StateFile, _ bundle: VMBundle, _ read: VMBundleRead) -> Bool {
        switch file {
        case .configuration: bundle.configuration == read.configuration
        case .hostState: bundle.hostState == read.hostState
        case .snapshotManifest: bundle.snapshotManifest == read.snapshotManifest
        case .usbPairings: bundle.usbPairings == read.usbPairings
        }
    }

    // MARK: - Invariants

    @Test(
        "A field changed on disk after load survives an unrelated write to the same file",
        arguments: StateFile.allCases)
    func aFieldChangedOnDiskSurvivesAnotherWrite(_ file: StateFile) throws {
        try withBundle { url in
            let (library, instance) = try makeVM(at: url, access: CoordinatedBundleFileAccess())
            let bundle = instance.bundle
            try changeOnDisk(file, at: url)

            #expect(commitOwnChange(to: file, of: instance, in: library))

            let read = try onDisk(url)
            #expect(holdsOwnChange(file, read))
            #expect(holdsOtherChange(file, read))
            #expect(memoryMatchesDisk(file, bundle, read))
        }
    }

    @Test("A sidecar absent at load and present before a write keeps what it holds")
    func aSidecarCopiedInAfterLoadSurvivesAWrite() throws {
        try withBundle { url in
            let bundle = makeBundle(try onDisk(url))
            // The copy that was still arriving when the bundle was read.
            try Data(#"{"agentInstallNudgeDismissed":true}"#.utf8).write(
                to: url.appendingPathComponent("host-state.json"))

            try bundle.commitHostState { $0.displayPreference = .fullscreen }

            let read = try onDisk(url)
            #expect(read.hostState.agentInstallNudgeDismissed)
            #expect(read.hostState.displayPreference == .fullscreen)
            #expect(bundle.hostState == read.hostState)
        }
    }

    @Test("A configuration that no longer decodes refuses a write")
    func anUndecodableConfigurationRefusesAWrite() throws {
        try withBundle { url in
            let (library, instance) = try makeVM(at: url, access: CoordinatedBundleFileAccess())
            let before = instance.configuration
            let configURL = VMBundleLayout(bundleURL: url).configURL
            let corrupt = Data("{ not json".utf8)
            try corrupt.write(to: configURL)

            let write = try library.updateConfiguration(of: instance, as: .rename) {
                $0.name = "Renamed"
            }

            #expect(write.failedToSave)
            #expect(instance.configuration == before)
            #expect(try Data(contentsOf: configURL) == corrupt)
        }
    }

    /// This Mac keeps the local part for the VM `config.json` identifies, so
    /// a write that cannot learn which VM that is must not land as though
    /// the part were a new VM's: passthrough would read off while kept on.
    @Test("A host state write is refused while the configuration no longer says which VM the bundle is")
    func anUndecodableConfigurationRefusesAHostStateWrite() throws {
        try withBundle { url in
            try writer(url).update(.hostState) {
                $0.clipboardSharingEnabled = true
                $0.clipboardPassthroughEnabled = true
            }
            let configURL = VMBundleLayout(bundleURL: url).configURL
            let intact = try Data(contentsOf: configURL)
            try Data("{ not json".utf8).write(to: configURL)

            #expect(throws: (any Error).self) {
                try writer(url).update(.hostState) { $0.displayPreference = .fullscreen }
            }

            try intact.write(to: configURL)
            let read = try onDisk(url).hostState
            #expect(read.clipboardPassthroughEnabled)
            #expect(read.displayPreference == .inline)
        }
    }

    // MARK: - Reading

    /// Only absence means "nothing recorded": a file that is there but cannot
    /// be opened still holds state, whatever the reason it cannot be read.
    @Test("A host state that cannot be opened fails the read rather than reading as the defaults")
    func anUnopenableHostStateThrows() throws {
        try withBundle { url in
            let hostStateURL = url.appendingPathComponent("host-state.json")
            try writer(url).update(.hostState) { $0.startsAutomaticallyOnLaunch = true }
            try FileManager.default.setAttributes(
                [.posixPermissions: 0], ofItemAtPath: hostStateURL.path(percentEncoded: false))
            defer {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o644], ofItemAtPath: hostStateURL.path(percentEncoded: false))
            }

            #expect(throws: UnreadableConfigFile.self) { try onDisk(url) }
        }
    }

    @Test("A snapshot manifest that does not decode fails the read rather than reading as empty")
    func anUndecodableManifestThrows() throws {
        try withBundle { url in
            let layout = VMBundleLayout(bundleURL: url)
            try FileManager.default.createDirectory(
                at: layout.snapshotsDirectoryURL, withIntermediateDirectories: true)
            try Data("not json".utf8).write(to: url.appendingPathComponent("Snapshots/manifest.json"))

            #expect(throws: UnreadableConfigFile.self) { try onDisk(url) }
        }
    }

    // MARK: - Coding

    @Test("A pairing field the file does not carry decodes to its default")
    func pairingAbsentFieldsTakeTheirDefaults() throws {
        try withBundle { url in
            try Data(
                #"{"pairings":[{"key":"k","form":"serialNumber","displayName":"Drive","pairedAt":"2026-09-12T00:00:00Z"}]}"#
                    .utf8
            ).write(to: url.appendingPathComponent("usb-accessories.json"))

            let loaded = try onDisk(url).usbPairings

            #expect(loaded.pairings.count == 1)
            #expect(loaded.pairings.first?.receptacleLabel == nil)
        }
    }

    @Test("A committed manifest reads back as itself")
    func manifestRoundTrips() throws {
        try withBundle { url in
            let bundle = makeBundle(try onDisk(url))
            let taken = VMSnapshot(
                VMSnapshotRecord(
                    name: "Before the update", createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                    notes: "tools configured"),
                network: nil, diskImages: nil)
            let written = VMSnapshotManifest(snapshots: [taken], currentID: taken.id)

            try bundle.commitSnapshotManifest { $0 = written }

            #expect(try onDisk(url).snapshotManifest == written)
        }
    }

    @Test("A read snapshot carries the network device and disk images of the configuration it was taken under")
    func manifestCarriesEachSnapshotsMACAddress() throws {
        try withBundle { url in
            var configuration = VMConfiguration(
                name: "Captured", guestOS: .linux, bootMode: .efi, cpuCount: VMGuestOS.linux.hostCPUCount,
                memorySizeInGB: VMGuestOS.linux.hostMemorySize)
            configuration.macAddress = "aa:bb:cc:dd:ee:01"
            configuration.removableMedia = [RemovableMediaItem(path: "/Volumes/Shared/x.img", readOnly: true)]
            // Listed carrying some other address, which the manifest must not keep.
            let captured = VMSnapshot(
                name: "Captured", createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                macAddress: "aa:bb:cc:dd:ee:09")
            let unrecorded = snapshot("No settings")
            // The file a capture writes into the snapshot's directory.
            let snapshotLayout = VMBundleLayout(bundleURL: url).snapshotLayout(id: captured.id)
            try FileManager.default.createDirectory(
                at: snapshotLayout.bundleURL, withIntermediateDirectories: true)
            try VMConfiguration.makeJSONEncoder().encode(configuration).write(to: snapshotLayout.configURL)
            try writer(url).update(.snapshotManifest) {
                $0 = VMSnapshotManifest(snapshots: [captured, unrecorded])
            }

            let loaded = try onDisk(url).snapshotManifest

            #expect(loaded.snapshot(id: captured.id)?.macAddress == "aa:bb:cc:dd:ee:01")
            #expect(loaded.snapshot(id: captured.id)?.network == VMCapturedNetwork(configuration))
            #expect(
                loaded.snapshot(id: captured.id)?.diskImages?.removableMedia?.map(\.path) == ["/Volumes/Shared/x.img"])
            #expect(loaded.snapshot(id: unrecorded.id) == unrecorded)
            // The snapshot's own configuration is where the address lives; the
            // manifest never records a second copy of it.
            let manifestData = try Data(contentsOf: url.appendingPathComponent("Snapshots/manifest.json"))
            #expect(!String(decoding: manifestData, as: UTF8.self).contains("macAddress"))
        }
    }

    // MARK: - Machine files

    /// A bundle over a real directory holding `config.json` and a main disk.
    private func makeOnDiskBundle() throws -> VMBundle {
        let url = scratch.url.appendingPathComponent("kernova-bundle.kernova", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try VMStagedBundle.fixtureForTesting(at: url, access: CoordinatedBundleFileAccess()).writeInitial(
            VMConfiguration(
                name: "Machine VM", guestOS: .linux, bootMode: .efi, cpuCount: VMGuestOS.linux.hostCPUCount,
                memorySizeInGB: VMGuestOS.linux.hostMemorySize))
        try Data("live-disk".utf8).write(to: VMBundleLayout(bundleURL: url).diskImageURL)
        return makeBundle(try onDisk(url))
    }

    private func text(at url: URL) -> String? {
        (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    @Test("A suspended capture clones the suspend slot and leaves it in place")
    func captureSuspendSlotClonesTheSlot() async throws {
        let bundle = try makeOnDiskBundle()
        let id = UUID()
        try Data("slot".utf8).write(to: VMBundleLayout(bundleURL: bundle.url).saveFileURL)

        try await withOperation(on: bundle) { context in
            _ = try await context.bundle.prepareSnapshot(id, configuration: bundle.configuration)
            try await context.bundle.captureSuspendSlot(intoSnapshot: id)
        }

        #expect(text(at: VMBundleLayout(bundleURL: bundle.url).snapshotLayout(id: id).saveFileURL) == "slot")
        #expect(text(at: VMBundleLayout(bundleURL: bundle.url).saveFileURL) == "slot")
    }

    @Test("The restore plan lists what the snapshot captured, not what the VM configures now")
    func planListsTheCapturedDisks() async throws {
        let bundle = try makeOnDiskBundle()
        let layout = VMBundleLayout(bundleURL: bundle.url)
        let extraID = UUID()
        let extraPath = "AdditionalDisks/\(extraID.uuidString).asif"
        try FileManager.default.createDirectory(
            at: layout.bundleURL.appendingPathComponent("AdditionalDisks"), withIntermediateDirectories: true)
        try Data("extra-disk".utf8).write(to: layout.bundleURL.appendingPathComponent(extraPath))
        var captured = bundle.configuration
        captured.storageDisks = NamedList(repairing: [
            StorageDisk(path: "Disk.asif", isInternal: true),
            StorageDisk(id: extraID, path: extraPath, isInternal: true),
        ])
        let snapshot = VMSnapshot(name: "Before", kind: .cold, macAddress: nil)

        let plan = try await withOperation(on: bundle) { context in
            let prepared = try await context.bundle.prepareSnapshot(snapshot.id, configuration: captured)
            try await context.bundle.captureDisks(
                intoSnapshot: snapshot.id, relativePaths: prepared.relativePaths)
            return try await context.bundle.planRestore(from: snapshot)
        }

        #expect(plan.relativePaths.contains(extraPath))
        #expect(plan.configuration.storageDisks == captured.storageDisks)
    }

    @Test("A partial capture's directory is removed outright, and a listed one is trashed")
    func snapshotDirectoriesAreRemovedOrTrashed() async throws {
        let bundle = try makeOnDiskBundle()
        let layout = VMBundleLayout(bundleURL: bundle.url)
        let partial = UUID()
        let listed = UUID()

        try await withOperation(on: bundle) { context in
            _ = try await context.bundle.prepareSnapshot(partial, configuration: bundle.configuration)
            _ = try await context.bundle.prepareSnapshot(listed, configuration: bundle.configuration)

            await context.bundle.removeSnapshotDirectory(partial)
            try await context.bundle.discardSnapshot(listed)
        }

        #expect(!exists(layout.snapshotDirectoryURL(id: partial)))
        #expect(fileSystem.trashedURLs == [layout.snapshotDirectoryURL(id: listed)])
    }

    @Test("An in-bundle disk is written inside the bundle, and trashed from there")
    func internalDisksAreWrittenAndTrashedInBundle() async throws {
        let bundle = try makeOnDiskBundle()
        let diskImages = MockDiskImageService()
        let id = UUID()

        try await withOperation(on: bundle) { context in
            let relativePath = try await context.bundle.createInternalDisk(
                id: id, sizeInGB: 16, using: diskImages)
            try await context.bundle.trashInternalDisk(atRelativePath: relativePath)
        }

        let diskURL = bundle.url.appendingPathComponent("AdditionalDisks/\(id.uuidString).asif")
        #expect(diskImages.lastCreatedDiskImageURL == diskURL)
        #expect(fileSystem.trashedURLs == [diskURL])
    }
}

extension VMBundle {
    /// Commits as the write of an operation holding a stopped VM over this
    /// bundle, whose permit writes every field — for the tests that exercise
    /// the bundle's files rather than a verb or the field classes.
    fileprivate func permitted(_ commit: (borrowing VMEditPermit) throws -> Void) throws {
        let instance = VMInstance(
            bundle: self, rest: .stopped, preferences: makeTestPreferences(), hostPasteboard: FakePasteboard(),
            bundleProducts: .testing)
        try instance.activity.performNow(.creatingStorageDisk) { context in
            try commit(context.permit)
            return .rest(.asStarted, ())
        }
    }

    fileprivate func commitHostState(_ change: (inout VMHostState) throws -> Void) throws {
        try permitted { try $0.bundle.commitHostState(change) }
    }

    fileprivate func commitSnapshotManifest(
        _ change: (inout VMSnapshotManifest) throws -> Void
    ) throws {
        try permitted { try $0.bundle.commitSnapshotManifest(change) }
    }

    fileprivate func commitUSBPairings(
        _ change: (inout USBAccessoryPairingSet) throws -> Void
    ) throws {
        try permitted { try $0.bundle.commitUSBPairings(change) }
    }
}
