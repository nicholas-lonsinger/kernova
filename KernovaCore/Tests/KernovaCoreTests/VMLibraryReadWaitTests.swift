import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// What a request waits on while a bundle's read is under way, which bundle
/// is a VM when two hold one identifier, and what a VM writes once its
/// bundle's directory is replaced — each driven with a real coordinated write
/// claim on a bundle in the VMs directory.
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
        VMCommandCore(
            library: library, lifecycle: library.lifecycle, storageService: storage,
            diskImageService: MockDiskImageService(), fileSystem: fileSystem, preferences: preferences)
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

    // MARK: - Every VM

    /// A front door's request about every VM.
    enum EveryVMRequest: String, CaseIterable, Sendable {
        /// `kernova list`.
        case socketList
        /// A Shortcuts query for every VM.
        case shortcutsQuery
        /// The Spotlight index's write of the whole library at launch.
        case spotlightSync
    }

    /// Where a request issued through a front door stands.
    @MainActor
    private final class Answer {
        /// The VMs it answered with, once it has.
        var ids: Set<UUID>?
    }

    @Test(
        "A request about every VM made at readiness, while a bundle's read waits, answers with every VM once it lands",
        arguments: EveryVMRequest.allCases)
    func everyVMRequestAnswersWithEveryVM(_ request: EveryVMRequest) async throws {
        let storage = MockVMStorageService()
        let library = makeLibrary(storage: storage)
        let core = makeCore(over: library, storage: storage)
        let vmsDir = try storage.vmsDirectory
        let written = try makeDiskBundle(named: "A Being Written", in: vmsDir)
        let ready = try makeDiskBundle(named: "B Ready", in: vmsDir)
        let claim = try await HeldWriteClaim.taken(on: written.url)
        defer { claim.release() }
        _ = try await Task { await library.startLibrary() }.joined()
        try await waitForChange { library.instances.contains { $0.id == ready.id } }

        let answer = Answer()
        let index = RecordingVMEntityIndex()
        var gateway: VMIntentGateway?
        switch request {
        case .socketList:
            let router = VMCommandEnvelopeRouter(commands: core)
            let query = VMListQuery(filter: VMLibraryFilter(), networks: [], tags: [], groups: [], sort: .manual)
            Task {
                let response = await router.respond(to: VMCommandRequest(verb: .list(query)))
                guard case .summaries(let vms) = response.result else { return }
                answer.ids = Set(vms.map(\.id))
            }
        case .shortcutsQuery:
            let shortcuts = VMIntentGateway(
                commands: core, readiness: LibraryReadiness(awaitReady: {}), index: index,
                record: makeTestIndexRecord())
            gateway = shortcuts
            Task { answer.ids = Set(await shortcuts.vms().map(\.id)) }
        case .spotlightSync:
            // Both were indexed by the run before this one.
            gateway = VMIntentGateway(
                commands: core, readiness: LibraryReadiness(awaitReady: {}), index: index,
                record: makeTestIndexRecord([written.id, ready.id]))
            index.onWrite = { answer.ids = answer.ids ?? Set($0) }
        }
        // Answered, or waiting on the read the claim holds back.
        try await yield { answer.ids != nil || !library.readWaiters.isEmpty }
        claim.release()
        try await yield { answer.ids != nil }

        #expect(answer.ids == [written.id, ready.id])
        #expect(!index.removed.contains(written.id))
        withExtendedLifetime(gateway) {}
    }

    // MARK: - By Name

    @Test("A request by name waits on the bundles that could take the name, and on no bundle added after its VM's")
    func aNameRequestWaitsOnTheBundlesThatCouldTakeTheName() async throws {
        let storage = MockVMStorageService()
        let library = makeLibrary(storage: storage)
        let core = makeCore(over: library, storage: storage)
        let router = VMCommandEnvelopeRouter(commands: core)
        let vmsDir = try storage.vmsDirectory
        let original = try makeDiskBundle(
            named: "Build", in: vmsDir,
            configuration: configuration(named: "Build", createdAt: Date(timeIntervalSince1970: 1_000_000)))
        // Dropped in while Kernova was quit, storing the same name.
        let dropped = try makeDiskBundle(
            named: "Build From Elsewhere", in: vmsDir,
            configuration: configuration(named: "Build", createdAt: Date(timeIntervalSince1970: 2_000_000)))
        let claim = try await HeldWriteClaim.taken(on: original.url)
        defer { claim.release() }
        _ = try await Task { await library.startLibrary() }.joined()
        try await waitForChange { library.instances.contains { $0.id == dropped.id } }

        let answer = Answer()
        Task {
            let response = await router.respond(to: VMCommandRequest(verb: .info(.name("Build"))))
            guard case .info(let info) = response.result else { return }
            answer.ids = [info.id]
        }
        try await yield { answer.ids != nil || !library.readWaiters.isEmpty }
        claim.release()
        try await yield { answer.ids != nil }
        #expect(answer.ids == [original.id])

        // A bundle added after the VM that goes by the name can't take it, so
        // its read holds back nothing that names the VM.
        let later = try makeDiskBundle(
            named: "Build Later", in: vmsDir,
            configuration: configuration(named: "Build", createdAt: Date(timeIntervalSince1970: 500_000)))
        let laterClaim = try await HeldWriteClaim.taken(on: later.url)
        defer { laterClaim.release() }
        library.reconcileWithDisk()
        #expect(library.entries.contains { $0.pending != nil })
        let response = try await Task { await router.respond(to: VMCommandRequest(verb: .info(.name("Build")))) }
            .joined()
        guard case .info(let info) = response.result else {
            Issue.record("the request by name was refused: \(response.result)")
            return
        }
        #expect(info.id == original.id)
        #expect(laterClaim.isHeld)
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

    // MARK: - A Replaced Directory

    @Test("A running VM whose bundle directory is replaced writes nothing into the bundle now there, and keeps running")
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
    }
}

/// A ``VMEntityIndexing`` that records what it was told to hold.
@MainActor
private final class RecordingVMEntityIndex: VMEntityIndexing {
    /// Called with every write's identifiers.
    var onWrite: (([UUID]) -> Void)?
    private(set) var removed: Set<UUID> = []

    func index(_ vms: [VMEntity]) async throws {
        onWrite?(vms.map(\.id))
    }

    func remove(_ ids: [UUID]) async throws {
        removed.formUnion(ids)
    }
}
