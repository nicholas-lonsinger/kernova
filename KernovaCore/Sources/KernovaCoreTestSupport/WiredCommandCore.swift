import Foundation
import KernovaAgentHost
import KernovaCommandModel
import KernovaKit

#if SWIFT_PACKAGE
import KernovaTestSupport
import KernovaTransferProgress
#endif

@testable import KernovaCore

/// A real ``VMCommandCore`` over a wired library and mock services, with the
/// display it surfaces and the failures it reports recorded rather than
/// presented — what a front door's tests drive in place of the AppKit adapter.
///
/// A test overriding one of those hooks replaces its recording.
@MainActor
final class WiredCommandCore {
    let core: VMCommandCore
    let library: VMLibrary
    let lifecycle: VMLifecycleCoordinator
    let storage: MockVMStorageService
    let machineFiles: MockVMBundleMachineFiles
    let fileSystem: MockFileSystem
    let vmnet: ScriptedVmnetNetworks
    let arpTable: ScriptedARPTable
    let authority: MockSandboxSourceAuthority
    let preferences: AppPreferences
    /// The library's password store, read by identifier — the one way to ask
    /// about an arrival that never became a VM.
    let passwords: InMemoryGuestAccountPasswordStore

    let diskImages: MockDiskImageService
    let removableMedia: MockRemovableMediaDeviceService
    /// The accessory service the harness was given, if any.
    let usbAccessories: MockUSBAccessoryService?

    /// Present when the harness was given an accessory service: the core
    /// reports user attaches and detaches to it, and it is held here because
    /// the core reaches it weakly. Nothing wires
    /// `library.onSessionStarted`, so a session coming up takes no
    /// paired accessory back.
    let pairingCoordinator: USBAccessoryCoordinator?

    /// Each VM ``VMCommandCore/surfaceDisplay`` put in front of the user.
    private(set) var surfacedDisplays: [UUID] = []
    /// Each failure ``VMCommandCore/onFailure`` received.
    private(set) var failures: [CommandError] = []
    /// Fires each time ``failures`` grows: an unattended failure is reported
    /// from the task that ran it, so a test awaits it.
    let failureReported = AsyncGate()

    init(
        virtualization: any VirtualizationProviding = MockVirtualizationService(),
        installService: any MacOSInstallProviding = MockMacOSInstallService(),
        diskImages: MockDiskImageService = MockDiskImageService(),
        usbAccessoryPassthrough: USBAccessoryPassthrough = .unavailable(.needsEntitlement),
        removableMedia: MockRemovableMediaDeviceService = MockRemovableMediaDeviceService(),
        storage: MockVMStorageService = MockVMStorageService(),
        fileSystem: MockFileSystem = MockFileSystem(),
        entitlements: EntitlementService = .entitled,
        networks: VMNetworkDirectory = VMNetworkDirectory(fileURL: nil),
        organization: VMOrganizationDirectory = VMOrganizationDirectory(fileURL: nil),
        preferences: AppPreferences = makeTestPreferences(),
        virtualizationHost: any VirtualizationHostProviding = FakeVirtualizationHost(),
        bundleProducts: AppBundleProducts = .testing,
        clock: any EngineClock = makePlatformEngineClock()
    ) {
        let machineFiles = MockVMBundleMachineFiles(files: storage.files, fileSystem: fileSystem)
        let vmnet = ScriptedVmnetNetworks()
        let arpTable = ScriptedARPTable()
        let passwords = InMemoryGuestAccountPasswordStore()
        let lifecycle = makeTestLifecycle(
            virtualization: virtualization,
            installService: installService,
            removableMedia: removableMedia,
            usbAccessoryPassthrough: usbAccessoryPassthrough,
            fileSystem: fileSystem)
        let library = makeWiredLibrary(
            storage: storage,
            machineFiles: machineFiles,
            lifecycle: lifecycle,
            fileSystem: fileSystem,
            preferences: preferences,
            vmnetNetworks: vmnet.service,
            arpTable: arpTable,
            entitlements: entitlements,
            networks: networks,
            organization: organization,
            guestAccountPasswords: passwords,
            bundleProducts: bundleProducts,
            virtualizationHost: virtualizationHost)
        let core = VMCommandCore(
            library: library,
            lifecycle: lifecycle,
            storageService: storage,
            diskImageService: diskImages,
            fileSystem: fileSystem,
            preferences: preferences,
            clock: clock)
        let authority = MockSandboxSourceAuthority()
        core.sourceAuthority = authority

        self.core = core
        self.library = library
        self.lifecycle = lifecycle
        self.storage = storage
        self.machineFiles = machineFiles
        self.fileSystem = fileSystem
        self.vmnet = vmnet
        self.arpTable = arpTable
        self.authority = authority
        self.preferences = preferences
        self.passwords = passwords
        self.usbAccessories = usbAccessoryPassthrough.service as? MockUSBAccessoryService
        self.diskImages = diskImages
        self.removableMedia = removableMedia

        let pairingCoordinator = USBAccessoryCoordinator(lifecycle: lifecycle, library: library)
        core.usbAccessoryPairings = pairingCoordinator
        self.pairingCoordinator = pairingCoordinator

        core.surfaceDisplay = { [weak self] in self?.surfacedDisplays.append($0.id) }
        core.onFailure = { [weak self] failure, _, _ in
            self?.failures.append(failure)
            self?.failureReported.notify()
        }
    }

    /// Registers a fixture VM in the library, wired as a load would have left
    /// it — ``RegisteredVMInstanceFixture/register(name:lifecycle:guestOS:snapshots:library:preferences:hostState:agentConnector:mutate:)``'s
    /// defaults, networking off unless `mutate` turns it back on.
    @discardableResult
    func register(
        name: String = "Wired", lifecycle: VMLifecycle = .stopped, guestOS: VMGuestOS = .linux,
        snapshots: [VMSnapshot] = [], hostState: VMHostState = VMHostState(),
        agentConnector: (any HostConnectionMaking)? = nil,
        mutate: (inout VMConfiguration) -> Void = { _ in }
    ) -> VMInstance {
        RegisteredVMInstanceFixture.register(
            name: name, lifecycle: lifecycle, guestOS: guestOS, snapshots: snapshots, library: library,
            preferences: preferences, hostState: hostState, agentConnector: agentConnector, mutate: mutate)
    }

    /// Registers a VM with a `kind` baseline snapshot and a cold `other` one,
    /// in Ephemeral Mode on the baseline when `ephemeral`, its last session
    /// unsettled when `unsettled`, placed at `lifecycle` — a live or suspended one
    /// as a bring-up or a suspend leaves it.
    func registerWithBaseline(
        baseline kind: VMSnapshotKind = .warm, other otherKind: VMSnapshotKind = .cold,
        ephemeral: Bool = true, unsettled: Bool = false, lifecycle: VMLifecycle = .stopped,
        mutate: (inout VMConfiguration) -> Void = { _ in }
    ) throws -> (instance: VMInstance, baseline: VMSnapshot, other: VMSnapshot) {
        // The newer of the two, so it is the one an enable pins.
        let baseline = VMSnapshot(
            name: "Clean", createdAt: Date(timeIntervalSince1970: 1_700_001_000), kind: kind,
            macAddress: nil)
        let other = VMSnapshot(
            name: "Other", createdAt: Date(timeIntervalSince1970: 1_700_000_000), kind: otherKind,
            macAddress: nil)
        var hostState = ephemeral ? VMHostState.ephemeral(baseline: baseline.id) : VMHostState()
        hostState.hasUnsettledSession = unsettled
        let instance = register(
            name: "Throwaway", snapshots: [baseline, other], hostState: hostState, mutate: mutate)
        // What each snapshot's own config.json holds, so a revert reads it back
        // and a bring-up after it finds the baseline readable.
        for snapshot in [baseline, other] {
            machineFiles.setCapturedConfiguration(instance.configuration, for: snapshot.id)
            storage.files.setSnapshotConfiguration(
                instance.configuration, id: snapshot.id, at: instance.bundleURL)
        }
        try instance.bundle.refresh()
        if lifecycle == .suspended { try VMInstanceFixture.writeSaveFile(for: instance) }
        if lifecycle != .stopped { instance.activity.placeForTesting(lifecycle) }
        return (instance, baseline, other)
    }
}

extension WiredCommandCore {
    /// A wired core with the virtualization service it runs on kept at its own
    /// type, for a test that scripts that service; every other member reads
    /// through to the harness.
    @MainActor
    @dynamicMemberLookup
    struct Scripted<Virtualization: VirtualizationProviding> {
        let wired: WiredCommandCore
        let virtualization: Virtualization

        /// `wired`, with the service its lifecycle runs on read back at
        /// `Virtualization`; a harness built over another service is a
        /// mistake in the test.
        init(_ wired: WiredCommandCore) {
            guard let virtualization = wired.lifecycle.virtualizationService as? Virtualization else {
                preconditionFailure("The harness runs on \(type(of: wired.lifecycle.virtualizationService))")
            }
            self.wired = wired
            self.virtualization = virtualization
        }

        subscript<Value>(dynamicMember keyPath: KeyPath<WiredCommandCore, Value>) -> Value {
            wired[keyPath: keyPath]
        }
    }
}
