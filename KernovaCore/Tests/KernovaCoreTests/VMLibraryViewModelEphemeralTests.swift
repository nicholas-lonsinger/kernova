import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// The Ephemeral Mode policy: what a power-off returns the VM to, and what it
/// leaves alone.
@Suite("VMLibraryViewModel Ephemeral Mode Tests", .serialized, .caseScoped)
@MainActor
struct VMLibraryViewModelEphemeralTests {
    private let presenter = MockVMLibraryPresenting()
    private let preferences = makeTestPreferences()

    private struct Harness {
        let viewModel: VMLibraryViewModel
        let storage: MockVMStorageService
        let machineFiles: MockVMBundleMachineFiles
        let instance: VMInstance
        let baseline: VMSnapshot
        let later: VMSnapshot
    }

    /// Registers an Ephemeral VM's bundle, its two snapshots, and what each of
    /// them captured, and answers the pair.
    private func seedVM(
        named name: String, storage: MockVMStorageService, unsettled: Bool
    ) throws -> (config: VMConfiguration, baseline: VMSnapshot, later: VMSnapshot) {
        let baseline = VMSnapshot(
            name: "\(name) clean install", createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            kind: .warm, macAddress: nil)
        let later = VMSnapshot(
            name: "\(name) mid-session", createdAt: Date(timeIntervalSince1970: 1_700_001_000), macAddress: nil)

        let config = VMConfiguration(
            name: name, guestOS: .linux, bootMode: .efi, cpuCount: VMGuestOS.linux.hostCPUCount,
            memorySizeInGB: VMGuestOS.linux.hostMemorySize)
        let bundleURL = try storage.bundleURL(for: config)
        storage.setConfiguration(config, at: bundleURL)
        var hostState = VMHostState(hasUnsettledSession: unsettled)
        hostState.applyEphemeralMode(enabled: true, baseline: baseline.id)
        storage.setHostState(hostState, at: bundleURL)
        storage.files.setManifest(
            VMSnapshotManifest(snapshots: [baseline, later], currentID: later.id), at: bundleURL)
        // What each snapshot's own config.json holds, so a revert has something
        // to read back.
        for snapshot in [baseline, later] {
            storage.files.setSnapshotConfiguration(config, id: snapshot.id, at: bundleURL)
        }
        return (config, baseline, later)
    }

    /// Loads an Ephemeral VM through the view model — the path that wires the
    /// power-off hook — carrying two snapshots, the older of which is its
    /// baseline, and running.
    ///
    /// With `unsettled`, the VM's last session ended unsettled — what a copy of
    /// Kernova dying under it leaves — and the VM is left where the load left
    /// it.
    private func makeHarness(unsettled: Bool = false) async throws -> Harness {
        let storage = MockVMStorageService()
        let snapshots = MockVMBundleMachineFiles()

        let seeded = try seedVM(named: "Throwaway", storage: storage, unsettled: unsettled)

        let viewModel = VMLibraryViewModel(
            storageService: storage,
            diskImageService: MockDiskImageService(),
            machineFiles: snapshots,
            virtualizationHost: FakeVirtualizationHost(),
            virtualizationService: .testing(),
            installService: MockMacOSInstallService(),
            ipswService: MockIPSWService(),
            localImageInspector: MockLocalRestoreImageInspector(),
            removableMediaDeviceService: MockRemovableMediaDeviceService(),
            bridgedInterfaces: MockBridgedInterfaceProvider(),
            fileSystem: MockFileSystem(),
            downloadsDirectory: makeTestDownloadsDirectory(),
            preferences: preferences,
            vmnetNetworks: VmnetNetworkService.scripted(),
            arpTable: ScriptedARPTable(),
            entitlements: .entitled,
            hostNotifications: .isolated(),
            hostPasteboard: FakePasteboard(),
            bundleProducts: .testing
        )
        viewModel.presenter = presenter
        await viewModel.library.loadVMs()
        let instance = try #require(
            viewModel.instances.first { $0.configuration.id == seeded.config.id })
        if !unsettled { instance.place(.running(sessionID: UUID())) }

        return Harness(
            viewModel: viewModel, storage: storage, machineFiles: snapshots,
            instance: instance, baseline: seeded.baseline, later: seeded.later)
    }

    /// Awaits the guest's power-off and every revert it started, if it started
    /// any.
    private func settleEphemeralRevert(_ harness: Harness) async throws {
        try await waitForChange { !harness.instance.hasLiveVirtualMachine }
        try await harness.viewModel.library.waitForRevertsToSettle()
    }

    // MARK: - Power-off

    @Test("A power-off takes back the settings edited since the baseline, and no host state but the session it settles")
    func revertKeepsTheHostState() async throws {
        let harness = try await makeHarness()
        let instance = harness.instance
        let capturedAutoResizes = instance.configuration.displayAutoResizes
        try harness.viewModel.library.updateSettings(
            of: instance, as: [.liveKeys, .hostPresentation, .observations, .clipboardPassthroughGrant],
            configuration: { $0.displayAutoResizes = !capturedAutoResizes },
            hostState: {
                $0.startsAutomaticallyOnLaunch = true
                $0.clipboardSharingEnabled = true
                $0.clipboardPassthroughEnabled = true
                $0.displayPreference = .fullscreen
                $0.lastFullscreenDisplayID = 4_280_803_137
                $0.agentInstallNudgeDismissed = true
                $0.tags = [UUID()]
            }
        )
        .get()
        #expect(instance.hostState.clipboardPassthroughIsEffective)
        // The revert settles the session it ends, and takes back no other
        // host state.
        var editedHostState = instance.hostState
        editedHostState.hasUnsettledSession = false

        await harness.viewModel.stop(instance)
        try await settleEphemeralRevert(harness)

        #expect(harness.machineFiles.restoredSnapshotIDs == [harness.baseline.id])
        #expect(instance.configuration.displayAutoResizes == capturedAutoResizes)
        #expect(instance.hostState == editedHostState)
        #expect(harness.storage.hostStates[instance.bundleURL] == editedHostState)
    }

    @Test("A baseline revert that fails surfaces the error")
    func failedBaselineRevertSurfacesTheError() async throws {
        let harness = try await makeHarness()
        harness.machineFiles.setStageRestoreError(VMSnapshotError.snapshotMissingSavedState)

        await harness.viewModel.stop(harness.instance)
        try await settleEphemeralRevert(harness)

        #expect(presenter.showError)
        // The files never landed, so the VM's state does not descend from the
        // baseline and the marker says so.
        #expect(harness.instance.snapshotManifest.currentID == harness.later.id)
    }

    // MARK: - Launch

    @Test("A VM whose last session ended unsettled reverts as the library loads, and the revert settles it")
    func launchRevertsAnUnsettledSession() async throws {
        let harness = try await makeHarness(unsettled: true)
        try await settleEphemeralRevert(harness)

        #expect(harness.machineFiles.restoredSnapshotIDs == [harness.baseline.id])
        #expect(!harness.instance.hostState.hasUnsettledSession)
        #expect(harness.instance.status == .suspended)
        #expect(!harness.instance.activity.holdsRunLock)
    }
}
