import Foundation
import KernovaAgentHost
import KernovaClipboardItems
import KernovaCommandModel
import KernovaPasteboard

#if SWIFT_PACKAGE
import KernovaStaging
import KernovaTestSupport
#endif

@testable import KernovaCore

/// A `VMInstance` whose bundle is read from `files`, with nothing wired into a
/// library, and the bundle a library builds its own fixture VMs from —
/// ``VMLibrary/admitFixture(name:guestOS:lifecycle:preferences:hostState:snapshots:pairings:files:mutate:)``.
@MainActor
enum VMInstanceFixture {
    /// The bundle URL is derived from the configuration `mutate` leaves behind,
    /// and the VM's clipboard runs over `hostPasteboard`.
    ///
    /// `hostState`, `snapshots` and `pairings` seed the bundle's files, which
    /// the instance then reads as a load would. `files` is where they live — a
    /// store of the instance's own unless the test passes one it also reads.
    /// `bundleFactory` builds the bundle — over a ``MockVMBundleMachineFiles``
    /// of the instance's own unless the test passes a factory over one it
    /// also reads.
    static func make(
        name: String = "Test VM",
        guestOS: VMGuestOS = .linux,
        lifecycle: VMLifecycle = .stopped,
        preferences: AppPreferences = makeTestPreferences(),
        hostState: VMHostState = VMHostState(),
        snapshots: VMSnapshotManifest = VMSnapshotManifest(),
        pairings: USBAccessoryPairingSet = USBAccessoryPairingSet(),
        files: InMemoryVMBundleFiles = InMemoryVMBundleFiles(),
        bundleFactory: VMBundle.Factory? = nil,
        bundleProducts: AppBundleProducts = .testing,
        agentConnector: (any HostConnectionMaking)? = nil,
        stagingRoot: ProcessStagingRoot = ClipboardFileStaging.processRoot,
        hostPasteboard: any ClipboardPasteboard = FakePasteboard(),
        mutate: (inout VMConfiguration) -> Void = { _ in }
    ) -> VMInstance {
        let read = seed(
            name: name, guestOS: guestOS, hostState: Self.hostState(hostState, placedAt: lifecycle),
            snapshots: snapshots, pairings: pairings, files: files, mutate: mutate)
        let instance = VMInstance(
            bundle: (bundleFactory ?? VMBundle.Factory(machineFiles: MockVMBundleMachineFiles(files: files)))
                .make(read, identity: nil),
            rest: .stopped, preferences: preferences,
            hostPasteboard: hostPasteboard, bundleProducts: bundleProducts,
            agentConnector: agentConnector, stagingRoot: stagingRoot)
        if lifecycle != .stopped { instance.activity.placeForTesting(lifecycle) }
        return instance
    }

    /// `hostState` as a VM placed at `lifecycle` holds it: a session in memory
    /// is one a bring-up began, which left that session unsettled
    /// (``VMHostState/hasUnsettledSession``).
    static func hostState(_ hostState: VMHostState, placedAt lifecycle: VMLifecycle) -> VMHostState {
        guard lifecycle.sessionID != nil else { return hostState }
        var placed = hostState
        placed.hasUnsettledSession = true
        return placed
    }

    /// A fresh configuration for a `guestOS` VM named `name`, with the
    /// resources the creation wizard gives one on this Mac — inside the bounds
    /// a configuration write is checked against.
    static func makeConfiguration(name: String, guestOS: VMGuestOS) -> VMConfiguration {
        VMConfiguration(
            name: name, guestOS: guestOS, bootMode: guestOS == .macOS ? .macOS : .efi,
            cpuCount: guestOS.hostCPUCount, memorySizeInGB: guestOS.hostMemorySize)
    }

    /// Seeds a fixture bundle's files into `files` and reads it back as a load
    /// would — what ``make(name:guestOS:lifecycle:preferences:hostState:snapshots:pairings:files:bundleFactory:bundleProducts:agentConnector:stagingRoot:hostPasteboard:mutate:)``
    /// and a library's fixture admission build their bundle from.
    static func seed(
        name: String, guestOS: VMGuestOS, hostState: VMHostState, snapshots: VMSnapshotManifest,
        pairings: USBAccessoryPairingSet, files: InMemoryVMBundleFiles,
        mutate: (inout VMConfiguration) -> Void
    ) -> VMBundleRead {
        var config = makeConfiguration(name: name, guestOS: guestOS)
        mutate(&config)
        let url = bundleURL(for: config.id)
        files.seed(config, hostState: hostState, snapshots: snapshots, pairings: pairings, at: url)
        return read(url, from: files)
    }

    /// Writes a fixture bundle as a real directory at ``bundleURL(for:)``,
    /// read and written through ``CoordinatedBundleFileAccess``, and reads it
    /// back as a load would — for a test that drives the real machine files or
    /// reads the bundle's files back off disk.
    ///
    /// `snapshots` is written before the read; each snapshot's MAC address is
    /// whatever its own `config.json` on disk holds when the bundle is read.
    static func seedOnDisk(
        name: String, guestOS: VMGuestOS, snapshots: VMSnapshotManifest,
        mutate: (inout VMConfiguration) -> Void
    ) throws -> VMBundleRead {
        var config = makeConfiguration(name: name, guestOS: guestOS)
        mutate(&config)
        let url = bundleURL(for: config.id)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let access = CoordinatedBundleFileAccess()
        let writer = VMStagedBundle.fixtureForTesting(at: url, access: access)
        try writer.writeInitial(config)
        if !snapshots.snapshots.isEmpty || snapshots.currentID != nil {
            try writer.update(.snapshotManifest) { $0 = snapshots }
        }
        return try VMBundleFiles(url: url, access: access).read()
    }

    /// What the bundle at `url` holds, read the way the library reads it.
    static func read(_ url: URL, from files: any VMBundleFileAccessing) -> VMBundleRead {
        do {
            return try VMBundleFiles(url: url, access: files).read()
        } catch {
            preconditionFailure("A fixture bundle could not be read: \(error)")
        }
    }

    /// The bundle a fixture VM with identifier `id` lives at — for a
    /// configuration that names paths inside it before the instance exists.
    /// It sits in the running test case's own scratch, which the case's end
    /// removes.
    nonisolated static func bundleURL(for id: UUID) -> URL {
        TestScratchDirectory.forCase(prefix: "VMFixtures").url
            .appendingPathComponent("\(id.uuidString).kernova", isDirectory: true)
    }

    /// Puts a suspend slot in `instance`'s bundle, creating the bundle
    /// directory — what every predicate that follows the file reads
    /// (``VMInstance/holdsSuspendedSession``).
    static func writeSaveFile(for instance: VMInstance) throws {
        try FileManager.default.createDirectory(
            at: instance.bundleURL, withIntermediateDirectories: true)
        try Data("suspend slot".utf8).write(to: instance.bundleLayout.saveFileURL)
    }

    /// Makes `instance`'s disk image a symbolic link to a file beside its
    /// bundle, creating the bundle directory.
    static func linkDiskImage(of instance: VMInstance) throws {
        try FileManager.default.createDirectory(
            at: instance.bundleURL, withIntermediateDirectories: true)
        let target = instance.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("\(instance.id.uuidString)-Disk.asif")
        try Data("disk".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(
            at: instance.bundleLayout.diskImageURL, withDestinationURL: target)
    }
}

extension VMBundle.Factory {
    /// A factory for fixture bundles no library holds: their configuration
    /// policy is a library's, over parts no library wires, so it has no VMs
    /// to refuse a MAC address or a disk image against or to watch.
    @MainActor
    init(machineFiles: any VMBundleMachineFileWorking) {
        let guestAddresses = GuestAddressObserver(
            reader: ScriptedARPTable(), vmnetNetworks: .scripted(), entitlements: .entitled)
        let macAddresses = VMMACAddressRegistry()
        let liveIdentities = VMLiveIdentities(macAddresses: macAddresses, preferences: makeTestPreferences())
        liveIdentities.roster = noVMs
        self.init(
            machineFiles: machineFiles,
            configurationPolicy: VMLibraryConfigurationPolicy(
                macAddresses: macAddresses, liveIdentities: liveIdentities,
                removableMedia: VMRemovableMediaReconciler(lifecycle: makeTestLifecycle()),
                guestAddresses: guestAddresses))
    }
}

/// The roster of a fixture bundle's configuration policy: a library with no
/// VMs, alive for the whole run because the policy holds its roster weakly.
@MainActor private let noVMs = StubVMInstanceRoster()

extension VMGuestOS {
    /// The CPU count the creation wizard gives a new guest of this OS on this
    /// Mac.
    var hostCPUCount: Int { defaultCPUCount(within: FakeVirtualizationHost.resourceLimits) }

    /// The memory the creation wizard gives a new guest of this OS on this Mac.
    var hostMemorySize: VMMemorySize { defaultMemorySize(within: FakeVirtualizationHost.resourceLimits) }
}

extension VMInstance {
    /// The status word this VM's state report states — what a test checks of
    /// where the VM is; tests only.
    var status: VMStatus { stateReport.status }

    /// The failure this VM's state report states; tests only.
    var failure: VMFailureReport? { stateReport.failure }
}
