import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Synchronization
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

@Suite("VMLibrary Tests", .serialized, .caseScoped)
@MainActor
struct VMLibraryTests {
    private let scratch = TestScratchDirectory(prefix: "VMLibraryTests")
    /// What the library asked a user to be told, in place of a presenter.
    ///
    /// Fresh per test (the struct is re-instantiated).
    private let failures = MockLibraryFailureSink()
    private let preferences = makeTestPreferences()
    /// Records trash/remove requests so nothing ever lands in the user's Trash.
    private let fileSystem = MockFileSystem()

    private func makeLibrary(
        storageService: MockVMStorageService = MockVMStorageService(),
        virtualizationService: MockVirtualizationService = MockVirtualizationService(),
        removableMediaDeviceService: any RemovableMediaAttaching = MockRemovableMediaDeviceService(),
        linuxImageResolveService: MockLinuxImageResolveService = MockLinuxImageResolveService(),
        downloadService: MockDownloadService = MockDownloadService(),
        downloadsDirectory: URL = makeTestDownloadsDirectory(),
        vmnetNetworks: VmnetNetworkService = .scripted(),
        arpTable: ScriptedARPTable = ScriptedARPTable(),
        appActivation: HostNotification = HostNotifications.isolated().appDidBecomeActive
    ) -> (VMLibrary, MockVMStorageService, MockVirtualizationService, any RemovableMediaAttaching) {
        let library = makeWiredLibrary(
            storage: storageService,
            machineFiles: VMBundleMachineFiles(fileSystem: fileSystem, platform: FakePlatformFiles()),
            lifecycle: makeTestLifecycle(
                virtualization: virtualizationService,
                removableMedia: removableMediaDeviceService,
                linuxImageResolveService: linuxImageResolveService,
                downloadService: downloadService,
                fileSystem: fileSystem,
                downloadsDirectory: downloadsDirectory),
            fileSystem: fileSystem,
            preferences: preferences,
            vmnetNetworks: vmnetNetworks,
            arpTable: arpTable,
            appActivation: appActivation)
        library.onFailure = { [failures] title, message, subject in
            failures.record(title: title, message: message, subject: subject)
        }
        library.onUnreadableFilesFound = { [failures] in failures.recordCheckRequest() }
        return (library, storageService, virtualizationService, removableMediaDeviceService)
    }

    // MARK: - Load

    @Test("startLibrary reclaims what an interrupted run left staged")
    func startLibraryReclaimsStagedBundles() async {
        let (library, storage, _, _) = makeLibrary()

        await library.startLibrary()

        #expect(storage.reclaimStagedBundlesCallCount == 1)
        #expect(library.hasLoadedLibrary == true)
    }

    @Test("A bundle read leaves an interrupted revert's staging in place, and the launch reclaim removes it")
    func launchReclaimsRestoreStaging() async throws {
        let storage = MockVMStorageService()
        let (library, _, _, _) = makeLibrary(storageService: storage)
        let config = VMConfiguration(
            name: "Interrupted", guestOS: .linux, bootMode: .efi, cpuCount: VMGuestOS.linux.hostCPUCount,
            memorySizeInGB: VMGuestOS.linux.hostMemorySize)
        let bundleURL = try storage.bundleURL(for: config)
        storage.setConfiguration(config, at: bundleURL)
        let staging = VMBundleLayout(bundleURL: bundleURL).restoreStagingURL
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("half-cloned".utf8).write(to: staging.appendingPathComponent("Disk.asif"))

        _ = await library.bundleReader.scan(at: bundleURL)
        #expect(FileManager.default.fileExists(atPath: staging.path(percentEncoded: false)))

        await library.startLibrary()
        #expect(!FileManager.default.fileExists(atPath: staging.path(percentEncoded: false)))
    }

    @Test("hasLoadedLibrary flips even when the bundle listing fails")
    func hasLoadedLibraryFlipsWhenListingFails() async {
        let storage = MockVMStorageService()
        storage.setListVMBundlesError(VMStorageError.bundleNotFound(scratch.url))

        let (library, _, _, _) = makeLibrary(storageService: storage)
        await library.loadVMs()

        // The read is over and the answer is "no VMs" — the UI must not wait
        // forever on a load that already failed.
        #expect(library.hasLoadedLibrary == true)
        #expect(library.instances.isEmpty)
        #expect(failures.showError == true)
        #expect(failures.errorSubject?.isLibrary == true)
    }

    // MARK: - Configuration Writes

    @Test("A reverted configuration keeps the name and identity the bundle holds")
    func commitRevertedConfigurationKeepsTheBundleIdentity() throws {
        let (library, storage, _, _) = makeLibrary()
        let instance = library.registerFixture(name: "Loaded")
        // Another copy renamed the VM and gave it a machine identifier after
        // this one read the bundle.
        var onDisk = instance.configuration
        onDisk.name = "Renamed Elsewhere"
        onDisk.genericMachineIdentifierData = Data([0x01, 0x02, 0x03])
        storage.files.setConfiguration(onDisk, at: instance.bundleURL)
        var captured = VMConfiguration(
            name: "Captured", guestOS: .linux, bootMode: .efi, cpuCount: VMGuestOS.linux.hostCPUCount,
            memorySizeInGB: VMGuestOS.linux.hostMemorySize)
        captured.memorySizeInGB = onDisk.memorySizeInGB.adding(gibibytes: 2)
        captured.genericMachineIdentifierData = Data([0x0A])

        try withOperationNow(on: instance) { context in
            try library.commitRevertedConfiguration(
                VMSnapshotRestorePlan(configuration: captured, relativePaths: [], kind: .cold),
                context.permit)
        }

        #expect(instance.configuration.name == "Renamed Elsewhere")
        #expect(instance.configuration.id == onDisk.id)
        #expect(instance.configuration.createdAt == onDisk.createdAt)
        #expect(instance.configuration.genericMachineIdentifierData == Data([0x01, 0x02, 0x03]))
        #expect(instance.configuration.memorySizeInGB == captured.memorySizeInGB)
        #expect(storage.bundles[instance.bundleURL] == instance.configuration)
    }

    // MARK: - Eviction

    @Test("reconcileWithDisk presents error when listing bundles fails")
    func reconcilePresentsErrorForFilesystemFailure() {
        let (library, storage, _, _) = makeLibrary()
        failures.reset()

        storage.setListVMBundlesError(VMStorageError.bundleNotFound(scratch.url))

        library.reconcileWithDisk()

        #expect(failures.showError == true)
        #expect(failures.errorMessage?.contains("VM bundle not found") == true)
        #expect(failures.errorSubject?.isLibrary == true)
    }

    /// A present but unreadable sidecar holds state nobody knows, so the VM stays
    /// out rather than entering with defaults a later write would put over it.
    @Test("A bundle whose host state cannot be read is reported and kept as an unreadable row")
    func unreadableHostStateKeepsTheBundleOut() async throws {
        let storage = MockVMStorageService()
        let goodConfig = VMConfiguration(
            name: "Good VM", guestOS: .linux, bootMode: .efi, cpuCount: VMGuestOS.linux.hostCPUCount,
            memorySizeInGB: VMGuestOS.linux.hostMemorySize)
        let goodURL = scratch.url
            .appendingPathComponent("\(goodConfig.id.uuidString).kernova", isDirectory: true)
        storage.setConfiguration(goodConfig, at: goodURL)
        let badURL = scratch.url
            .appendingPathComponent("unreadable-host-state.kernova", isDirectory: true)
        storage.setConfiguration(
            VMConfiguration(
                name: "Bad VM", guestOS: .linux, bootMode: .efi, cpuCount: VMGuestOS.linux.hostCPUCount,
                memorySizeInGB: VMGuestOS.linux.hostMemorySize), at: badURL)
        storage.setHostStateUnreadable(true, at: badURL)

        let (library, _, _, _) = makeLibrary(storageService: storage)
        await library.loadVMs()

        #expect(library.instances.map(\.name) == ["Good VM"])
        let row = try #require(library.entries.compactMap(\.unreadable).first)
        #expect(row.name == "Bad VM")
        #expect(row.file.location == .bundle(badURL, .hostState))
        #expect(failures.checkRequests == 1)
        #expect(storage.saveHostStateCallCount == 0)
    }

    // MARK: - A Bundle Another Process Is Writing

    /// A coordinated write another process holds on a bundle — as Universal
    /// Control held one on a drop it never finished — taken on a thread of its
    /// own and held until ``release()``.
    private final class HeldWriteClaim: Sendable {
        private let held = Mutex(false)
        private let changed = AsyncGate()
        private let released = DispatchSemaphore(value: 0)

        var isHeld: Bool { held.withLock { $0 } }

        /// The claim on the bundle at `url`, once coordination has granted it.
        static func taken(on url: URL) async throws -> HeldWriteClaim {
            let claim = HeldWriteClaim()
            let waits = OffTaskWaits()
            Thread.detachNewThread {
                var error: NSError?
                NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &error) { _ in
                    claim.held.withLock { $0 = true }
                    claim.changed.notify()
                    waits.run { try Backstop("the test's release of the write claim").wait(for: claim.released) }
                    claim.held.withLock { $0 = false }
                }
            }
            try await claim.changed.wait(named: "the write claim's grant") { claim.isHeld }
            return claim
        }

        func release() {
            released.signal()
        }
    }

    /// A `<name>.kernova` bundle on disk in `directory`, read through file
    /// coordination as any bundle another process puts there is.
    private func diskBundle(named name: String, in directory: URL) throws -> (url: URL, id: UUID) {
        let config = VMConfiguration(
            name: name, guestOS: .linux, bootMode: .efi, cpuCount: VMGuestOS.linux.hostCPUCount,
            memorySizeInGB: VMGuestOS.linux.hostMemorySize)
        let url = directory.appendingPathComponent("\(name).kernova", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try VMStagedBundle.fixtureForTesting(at: url, access: CoordinatedBundleFileAccess()).writeInitial(config)
        return (url, config.id)
    }

    @Test("A reconcile returns while another process writes a bundle, which waits in a row of its own as the rest join")
    func reconcileWaitsOnNoBundleBeingWritten() async throws {
        let storage = MockVMStorageService()
        let (library, _, _, _) = makeLibrary(storageService: storage)
        await library.loadVMs()
        let vmsDir = try storage.vmsDirectory
        // First by name, so a pass reading bundles in turn meets it first.
        let written = try diskBundle(named: "A Being Written", in: vmsDir)
        let dropped = try diskBundle(named: "B Dropped", in: vmsDir)
        let claim = try await HeldWriteClaim.taken(on: written.url)
        defer { claim.release() }

        library.reconcileWithDisk()

        #expect(claim.isHeld, "The pass returned only once the claim had ended")
        try await waitForChange { library.instances.contains { $0.id == dropped.id } }
        #expect(claim.isHeld)
        let row = try #require(library.entries.first { $0.name == "A Being Written" })
        #expect(row.vm == nil && row.arrival == nil)

        claim.release()
        try await waitForChange { library.instances.contains { $0.id == written.id } }
        #expect(library.entries.filter { $0.name == "A Being Written" }.count == 1)
    }

    @Test("A VM whose bundle is renamed on disk follows it there, not evicted and adopted anew")
    func renamedBundleKeepsItsVM() async throws {
        let storage = MockVMStorageService()
        let (library, _, _, _) = makeLibrary(storageService: storage)
        let vmsDir = try storage.vmsDirectory
        let bundle = try diskBundle(named: "Before", in: vmsDir)
        await library.loadVMs()
        let instance = try #require(library.instances.first { $0.id == bundle.id })
        let renamed = vmsDir.appendingPathComponent("After.kernova", isDirectory: true)
        try FileManager.default.moveItem(at: bundle.url, to: renamed)

        await library.reconcileWithDisk().settled()

        #expect(library.instances.count == 1)
        #expect(library.instances.first === instance)
        #expect(instance.bundleURL.lastPathComponent == "After.kernova")
    }

    @Test("A duplicate whose read lands after its VM was used is reported by its own name, and the VM keeps its bundle")
    func aLateDuplicateNeverMovesAVMOffItsBundle() async throws {
        let storage = MockVMStorageService()
        let (library, _, _, _) = makeLibrary(storageService: storage)
        let vmsDir = try storage.vmsDirectory
        let original = try diskBundle(named: "A Original", in: vmsDir)
        let copy = vmsDir.appendingPathComponent("B Copy.kernova", isDirectory: true)
        try FileManager.default.copyItem(at: original.url, to: copy)
        // Held so the copy's read lands first, and becomes the VM.
        let claim = try await HeldWriteClaim.taken(on: original.url)
        defer { claim.release() }

        let load = Task { await library.loadVMs() }
        try await waitForChange { library.instances.contains { $0.id == original.id } }
        let instance = try #require(library.instances.first { $0.id == original.id })
        #expect(instance.bundleURL.lastPathComponent == "B Copy.kernova")
        // The user acts on the VM, which writes into the bundle it was built
        // from.
        library.editConfiguration(of: instance) { $0.clipboardSharingEnabled.toggle() }
        let edited = instance.configuration.clipboardSharingEnabled
        claim.release()
        _ = try await load.joined()

        #expect(library.instances.count == 1)
        #expect(library.instances.first === instance)
        #expect(instance.bundleURL.lastPathComponent == "B Copy.kernova")
        #expect(instance.configuration.clipboardSharingEnabled == edited)
        #expect(failures.errorTitles == ["Duplicate Virtual Machine"])
        #expect(failures.errorMessage?.hasPrefix("\u{201C}A Original\u{201D}") == true)
    }

    @Test("The launch read loads every bundle but one another process writes, which waits in a row of its own")
    func launchLoadsAroundABundleBeingWritten() async throws {
        let storage = MockVMStorageService()
        let (library, _, _, _) = makeLibrary(storageService: storage)
        let vmsDir = try storage.vmsDirectory
        let written = try diskBundle(named: "A Being Written", in: vmsDir)
        let ready = try diskBundle(named: "B Ready", in: vmsDir)
        let claim = try await HeldWriteClaim.taken(on: written.url)
        defer { claim.release() }

        let load = Task { await library.loadVMs() }
        try await waitForChange { library.instances.contains { $0.id == ready.id } }

        #expect(claim.isHeld)
        let row = try #require(library.entries.first { $0.name == "A Being Written" })
        #expect(row.vm == nil && row.arrival == nil)

        claim.release()
        _ = try await load.joined()
        #expect(library.instances.contains { $0.id == written.id })
        #expect(library.entries.filter { $0.name == "A Being Written" }.count == 1)
    }

    @Test("The launch is ready once every bundle has a row, and only a request naming no VM waits on a write")
    func launchIsReadyWhileABundleIsBeingWritten() async throws {
        let storage = MockVMStorageService()
        let (library, _, _, _) = makeLibrary(storageService: storage)
        let core = VMCommandCore(
            library: library, lifecycle: library.lifecycle, storageService: storage,
            diskImageService: MockDiskImageService(), fileSystem: fileSystem, preferences: preferences)
        let vmsDir = try storage.vmsDirectory
        let written = try diskBundle(named: "A Being Written", in: vmsDir)
        let ready = try diskBundle(named: "B Ready", in: vmsDir)
        let claim = try await HeldWriteClaim.taken(on: written.url)
        defer { claim.release() }

        _ = try await Task { await library.startLibrary() }.joined()

        #expect(claim.isHeld, "The launch was ready only once the claim had ended")
        #expect(library.hasLoadedLibrary)
        #expect(library.entries.compactMap(\.pending).map(\.name).contains("A Being Written"))
        try await waitForChange { library.instances.contains { $0.id == ready.id } }
        // A VM the library holds answers at once; one it doesn't waits on the
        // reads under way, as its caller's own wait.
        await core.awaitAddressable(.name("B Ready"))
        let abandoned = Task { await core.awaitAddressable(.name("A Being Written")) }
        try await Backstop("the request's wait on the reads under way").run { @MainActor in
            while library.readWaiters.isEmpty { await Task.yield() }
        }
        abandoned.cancel()
        _ = try await abandoned.joined()
        #expect(claim.isHeld)
        let named = Task { await core.awaitAddressable(.name("A Being Written")) }
        claim.release()
        _ = try await named.joined()
        #expect(try core.resolve(.name("A Being Written")).id == written.id)
    }

    @Test("The config check answers while another process writes a bundle, naming that bundle as not read yet")
    func configCheckAnswersAroundABundleBeingWritten() async throws {
        let storage = MockVMStorageService()
        let (library, _, _, _) = makeLibrary(storageService: storage)
        let vmsDir = try storage.vmsDirectory
        let written = try diskBundle(named: "A Being Written", in: vmsDir)
        let ready = try diskBundle(named: "B Ready", in: vmsDir)
        let claim = try await HeldWriteClaim.taken(on: written.url)
        defer { claim.release() }
        _ = try await Task { await library.startLibrary() }.joined()
        try await waitForChange { library.instances.contains { $0.id == ready.id } }

        let check = try await Task { try await library.checkConfigFiles() }.joined()

        #expect(claim.isHeld, "The check answered only once the claim had ended")
        #expect(check.unreadable.isEmpty)
        #expect(check.beingRead.map(\.lastPathComponent) == ["A Being Written.kernova"])
    }

    @Test("A VM whose bundle leaves the VMs folder leaves the library at once, whatever another bundle's read waits on")
    func evictionWaitsOnNoOtherBundlesRead() async throws {
        let storage = MockVMStorageService()
        let (library, _, _, _) = makeLibrary(storageService: storage)
        let vmsDir = try storage.vmsDirectory
        let written = try diskBundle(named: "A Being Written", in: vmsDir)
        let gone = try diskBundle(named: "B Gone", in: vmsDir)
        let claim = try await HeldWriteClaim.taken(on: written.url)
        defer { claim.release() }
        let load = Task { await library.loadVMs() }
        try await waitForChange { library.instances.contains { $0.id == gone.id } }
        try FileManager.default.createDirectory(at: scratch.url, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: gone.url, to: scratch.url.appendingPathComponent("B Gone.kernova", isDirectory: true))

        library.reconcileWithDisk()

        #expect(claim.isHeld)
        #expect(!library.instances.contains { $0.id == gone.id })
        claim.release()
        _ = try await load.joined()
    }

    @Test("A catch-up read that read the bundle before a commit lands without taking the commit back")
    func aStaleCatchUpReadLeavesACommitStanding() async throws {
        let storage = MockVMStorageService()
        let (library, _, _, _) = makeLibrary(storageService: storage)
        let instance = library.registerFixture(name: "Alpha")
        let hold = storage.files.holdReadAnswers(at: instance.bundleURL)
        let caughtUp = Task { await library.catchUp(instance) }
        try await hold.awaitHeld()

        library.editConfiguration(of: instance) { $0.clipboardSharingEnabled.toggle() }
        let committed = instance.configuration
        hold.release()
        _ = try await caughtUp.joined()

        #expect(instance.configuration == committed)
    }

    // MARK: - USB Accessory Pairings

    /// A library over `storage`, whose bundle files hold every VM's pairings.
    private func makePairingLibrary() -> (VMLibrary, MockVMStorageService) {
        let storage = MockVMStorageService()
        // A process that passes accessories through, the only one that edits
        // pairings.
        let library = makeWiredLibrary(
            storage: storage, machineFiles: VMBundleMachineFiles(fileSystem: fileSystem, platform: FakePlatformFiles()),
            lifecycle: makeTestLifecycle(usbAccessoryPassthrough: .available(MockUSBAccessoryService())),
            fileSystem: fileSystem, preferences: preferences)
        library.onFailure = { [failures] title, message, subject in
            failures.record(title: title, message: message, subject: subject)
        }
        return (library, storage)
    }

    private func pairing(key: String) -> USBAccessoryPairing {
        USBAccessoryPairing(
            key: key, form: .serialNumber, displayName: "Samsung Type-C",
            receptacleLabel: "Port-USB-C@2", pairedAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test("Pairing an accessory takes its key off every other virtual machine")
    func pairUSBAccessoryIsLibraryWide() throws {
        let (library, _) = makePairingLibrary()
        let first = library.registerFixture(name: "First")
        let second = library.registerFixture(name: "Second")
        try library.updateUSBPairings(of: first) { $0.upsert(self.pairing(key: "k")) }

        try second.activity.edit(.pairingRules) {
            try library.pairUSBAccessory(pairing(key: "k"), $0)
        }

        #expect(first.usbPairings.isEmpty)
        #expect(second.usbPairings.pairings.map(\.key) == ["k"])
    }
}
