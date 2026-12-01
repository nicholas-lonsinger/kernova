import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// What automation waits on while a launch read is under way, which bundle is
/// a VM when two hold one identifier, what an import of a bundle still being
/// read does, and what a VM writes once its bundle's directory is replaced —
/// each driven with real bundles in the VMs directory, and a real coordinated
/// write claim where one is held.
@Suite("VMLibrary read waits", .serialized, .caseScoped)
@MainActor
struct VMLibraryReadWaitTests {
    private let scratch = TestScratchDirectory(prefix: "VMLibraryReadWaitTests")
    private let failures = MockLibraryFailureSink()
    private let preferences = makeTestPreferences()
    private let fileSystem = MockFileSystem()

    private func makeLibrary(storage: MockVMStorageService) -> VMLibrary {
        let library = makeWiredLibrary(
            storage: storage,
            machineFiles: VMBundleMachineFiles(fileSystem: fileSystem, platform: FakePlatformFiles()),
            lifecycle: makeTestLifecycle(fileSystem: fileSystem),
            fileSystem: fileSystem, preferences: preferences)
        library.onFailure = { [failures] title, message, subject in
            failures.record(title: title, message: message, subject: subject)
        }
        return library
    }

    private func makeCore(over library: VMLibrary, storage: MockVMStorageService) -> VMCommandCore {
        let core = VMCommandCore(
            library: library, lifecycle: library.lifecycle, storageService: storage,
            diskImageService: MockDiskImageService(), fileSystem: fileSystem, preferences: preferences)
        core.onFailure = { [failures] failure, _ in
            failures.record(title: failure.alertTitle, message: failure.message(in: .app), subject: .library)
        }
        return core
    }

    /// A configuration called `name`, created at `createdAt`.
    private func configuration(named name: String, createdAt: Date) -> VMConfiguration {
        var config = VMConfiguration(
            name: name, guestOS: .linux, bootMode: .efi, cpuCount: VMGuestOS.linux.hostCPUCount,
            memorySizeInGB: VMGuestOS.linux.hostMemorySize)
        config.createdAt = createdAt
        return config
    }

    /// Yields until `condition` holds.
    private func yield(until condition: @escaping @MainActor () -> Bool) async throws {
        try await Backstop("the condition").run { @MainActor in
            while !condition() { await Task.yield() }
        }
    }

    // MARK: - Automation at Launch

    @Test(
        "A request made at launch while another process writes a bundle waits for its read, then answers with every VM")
    func aRequestAtLaunchWaitsForEveryLaunchRead() async throws {
        let storage = MockVMStorageService()
        let library = makeLibrary(storage: storage)
        let core = makeCore(over: library, storage: storage)
        let vmsDir = try storage.vmsDirectory
        let written = try makeDiskBundle(named: "A Being Written", in: vmsDir)
        let ready = try makeDiskBundle(named: "B Ready", in: vmsDir)
        let claim = try await HeldWriteClaim.taken(on: written.url)
        defer { claim.release() }
        // Every front door waits on the one launch, as the app wires them.
        let readiness = LibraryReadiness(awaitReady: { _ = await library.startLibrary() })
        let shortcuts = VMIntentGateway(
            commands: core, readiness: readiness, index: MockVMEntityIndex(), record: makeTestIndexRecord())
        try await waitForChange { library.instances.contains { $0.id == ready.id } }

        let answer = Task { Set(await shortcuts.vms().map(\.id)) }
        #expect(!readiness.hasLanded, "The launch was ready while a bundle it listed was still being read")
        claim.release()

        #expect(try await answer.joined() == [written.id, ready.id])
    }

    // MARK: - Duplicates

    @Test("Of two bundles holding one identifier, the one bound before stays the VM whichever read lands first")
    func aBoundBundleStaysTheVMAcrossLaunches() async throws {
        let storage = MockVMStorageService()
        let vmsDir = try storage.vmsDirectory
        let original = try makeDiskBundle(named: "Dev", in: vmsDir)
        let copy = vmsDir.appendingPathComponent("Dev copy.kernova", isDirectory: true)
        try FileManager.default.copyItem(at: original.url, to: copy)

        // A launch where the copy is being written, so the original lands
        // first and becomes the VM.
        let first = makeLibrary(storage: storage)
        let heldCopy = try await HeldWriteClaim.taken(on: copy)
        let firstLoad = Task { await first.loadVMs() }
        try await waitForChange { first.instances.contains { $0.id == original.id } }
        heldCopy.release()
        _ = try await firstLoad.joined()
        #expect(first.instances.first { $0.id == original.id }?.bundleURL.lastPathComponent == "Dev.kernova")

        // The next launch, where the original is being written instead, so the
        // copy's read comes back first.
        failures.reset()
        let next = makeLibrary(storage: storage)
        let heldOriginal = try await HeldWriteClaim.taken(on: original.url)
        defer { heldOriginal.release() }
        let nextLoad = Task { await next.loadVMs() }
        try await yield { next.instances.contains { $0.id == original.id } || !next.readWaiters.isEmpty }
        heldOriginal.release()
        _ = try await nextLoad.joined()

        let instance = try #require(next.instances.first { $0.id == original.id })
        #expect(instance.bundleURL.lastPathComponent == "Dev.kernova")
        #expect(next.instances.count == 1)
        #expect(failures.errorTitles == ["Duplicate Virtual Machine"])
        #expect(failures.errorMessage?.hasPrefix("\u{201C}Dev copy.kernova\u{201D}") == true)
    }

    // MARK: - Importing a Bundle Being Read

    @Test(
        "An import of a bundle the library is still reading copies nothing and waits on no claim: the app selects its row, a script is refused"
    )
    func importingABundleBeingReadCopiesNothing() async throws {
        let storage = MockVMStorageService()
        let library = makeLibrary(storage: storage)
        let core = makeCore(over: library, storage: storage)
        let vmsDir = try storage.vmsDirectory
        _ = await library.loadVMs()
        // Another process writes a bundle into the VMs folder while Kernova
        // runs, and no reconcile has listed it yet.
        let dev = try makeDiskBundle(named: "Dev", in: vmsDir)
        let claim = try await HeldWriteClaim.taken(on: dev.url)
        defer { claim.release() }

        core.beginImports(from: [dev.url], intoFolder: nil)
        await #expect(throws: CommandError.self) { try await core.importVM(from: dev.url, waitForOutcome: true) }

        #expect(claim.isHeld, "An import waited out another process's write claim on the bundle")
        #expect(failures.errorTitles.isEmpty)
        #expect(library.selectedEntry?.pending?.name == "Dev")
        #expect(!library.entries.contains { $0.arrival != nil })
        claim.release()
        try await waitForChange { library.instances.contains { $0.id == dev.id } }
        #expect(library.entries.count == 1)
        #expect(failures.errorTitles.isEmpty)
    }

    // MARK: - Importing a Source Being Written

    @Test(
        "An import of a source another process is writing returns at once under a row of its own, claiming nothing, and two of them land as one VM once the claim ends"
    )
    func anImportOfASourceBeingWrittenWaitsInARowOfItsOwn() async throws {
        let storage = MockVMStorageService()
        let library = makeLibrary(storage: storage)
        let core = makeCore(over: library, storage: storage)
        _ = await library.loadVMs()
        let source = try scratch.importSource(name: "Dev")
        let claim = try await HeldWriteClaim.taken(on: source.url)
        defer { claim.release() }

        // The app's doors, twice over one source: a drop, then a Finder open.
        core.beginImports(from: [source.url], intoFolder: nil)
        core.beginImports(from: [source.url], intoFolder: nil)

        #expect(claim.isHeld, "An import waited out another process's write claim on its source")
        let rows = library.entries.compactMap(\.pendingImport)
        #expect(rows.map(\.name) == ["Dev", "Dev"])
        #expect(library.selectedEntry?.pendingImport === rows.first)
        #expect(library.arrivals.isEmpty)
        #expect(storage.stagedBundleURLs.isEmpty)
        claim.release()
        for row in rows { _ = try await row.landing.joined() }
        while let arrival = library.arrivals.first { _ = try await arrival.settled.joined() }

        #expect(library.instances.map(\.id) == [source.config.id])
        #expect(library.entries.count == 1)
        #expect(library.selectedInstance?.id == source.config.id)
        #expect(failures.errorTitles.isEmpty)
    }

    @Test(
        "An import of a source another process is writing ends when its caller is cancelled, or its row is, leaving nothing behind"
    )
    func aCancelledImportOfASourceBeingWrittenLeavesNothing() async throws {
        let storage = MockVMStorageService()
        let library = makeLibrary(storage: storage)
        let core = makeCore(over: library, storage: storage)
        _ = await library.loadVMs()
        let source = try scratch.importSource(name: "Dev")
        let claim = try await HeldWriteClaim.taken(on: source.url)
        defer { claim.release() }

        // A script's import, which waits for its read, ended by its caller.
        let scripted = Task { try await core.importVM(from: source.url, waitForOutcome: true) }
        try await waitForChange { library.entries.contains { $0.pendingImport != nil } }
        scripted.cancel()
        await #expect(throws: CommandError.self) { try await scripted.joined() }
        #expect(library.entries.isEmpty)

        // The app's, ended from its row.
        core.beginImports(from: [source.url], intoFolder: nil)
        let row = try #require(library.entries.first?.pendingImport)
        row.cancel()
        await #expect(throws: CancellationError.self) { try await row.landing.joined() }
        #expect(library.entries.isEmpty)

        #expect(claim.isHeld, "A cancel waited out another process's write claim on the source")
        #expect(storage.stagedBundleURLs.isEmpty)
        #expect(failures.errorTitles.isEmpty)
    }

    // MARK: - A Replaced Directory

    @Test(
        "A running VM whose bundle directory is replaced writes nothing into the bundle now there, keeps running, and still opens its display"
    )
    func aRunningVMWritesNothingIntoABundleReplacingItsOwn() async throws {
        let storage = MockVMStorageService()
        let library = makeLibrary(storage: storage)
        let core = makeCore(over: library, storage: storage)
        let instance = try library.registerOnDiskFixture(name: "Dev", phase: .running(sessionID: UUID()))
        let bundleURL = instance.bundleURL
        // A Finder Replace: the bundle leaves, and another takes its name.
        try FileManager.default.createDirectory(at: scratch.url, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: bundleURL, to: scratch.url.appendingPathComponent("Moved.kernova"))
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        try VMStagedBundle.fixtureForTesting(at: bundleURL, access: CoordinatedBundleFileAccess())
            .writeInitial(configuration(named: "Another", createdAt: Date(timeIntervalSince1970: 1_000_000)))
        let layout = VMBundleLayout(bundleURL: bundleURL)
        let configuration = try Data(contentsOf: layout.configURL)

        _ = try? library.updateConfiguration(of: instance, as: .liveKeys) { $0.clipboardSharingEnabled.toggle() }
        _ = try? await core.suspend(.id(instance.id))

        #expect(try Data(contentsOf: layout.configURL) == configuration)
        #expect(!FileManager.default.fileExists(atPath: layout.saveFileURL.path(percentEncoded: false)))
        #expect(instance.status == .running)
        // What reads the VM or shows its guest writes nothing into the bundle.
        #expect(instance.activity.decide(.affordance(.display), posture: .commit) == .admit)
        #expect(instance.activity.decide(.affordance(.inspect), posture: .commit) == .admit)
    }
}
