import Foundation
import KernovaCommandModel
import KernovaKit
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// The wait verb, driven against a wired library: what ends a wait besides
/// the condition, and what does not.
///
/// Each wait is armed before the change it waits through. Its deadline is the
/// sleep it parks on the gated clock, which it arms in the step that first
/// reads the condition, so a parked sleep is the proof the wait is running.
@Suite("VMCommandCore wait", .caseScoped)
@MainActor
struct VMCommandCoreWaitTests {
    private let preferences = makeTestPreferences()

    private typealias Harness = WiredCommandCore.Scripted<MockVirtualizationService>

    private func makeHarness(
        virtualization: MockVirtualizationService = MockVirtualizationService(),
        install: any MacOSInstallProviding = MockMacOSInstallService(), clock: GatedEngineClock
    ) -> Harness {
        Harness(
            WiredCommandCore(
                virtualization: virtualization, installService: install, preferences: preferences, clock: clock))
    }

    /// A wait for `condition` on the VM `id` names, returned once it is armed.
    private func armedWait(
        in harness: Harness, on id: UUID, until condition: WaitCondition, clock: GatedEngineClock
    ) async throws -> Task<VMInfo, any Error> {
        let wait = Task { try await harness.core.wait(.id(id), until: condition, timeout: 60) }
        try await clock.sleepRequested.wait { !clock.parked.isEmpty }
        return wait
    }

    /// An install-pending macOS VM: its start dispatches the setup and returns,
    /// so whatever happens next has no caller waiting on it.
    private func makeSetupPendingVM(in harness: Harness) -> VMInstance {
        harness.wired.register(name: "Fresh", lifecycle: .initialBoot, guestOS: .macOS) {
            $0.installContext = MacOSInstallContext(source: .localFile, localIPSWPath: "/tmp/restore.ipsw")
        }
    }

    // MARK: - A Failure Ends the Wait

    @Test("A Start failing while the wait runs ends it with the start's message; the failure before it began does not")
    func aStartFailureEndsTheWaitButNotTheOneBeforeIt() async throws {
        let virtualization = MockVirtualizationService()
        virtualization.startError = VirtualizationError.noVirtualMachine
        let clock = GatedEngineClock()
        let harness = makeHarness(virtualization: virtualization, clock: clock)
        let vm = harness.wired.register(name: "Flaky")
        _ = try? await harness.core.start(.id(vm.id), recovery: false, consent: .none)
        #expect(vm.status == .failed)

        let wait = try await armedWait(in: harness, on: vm.id, until: .running, clock: clock)
        // Transient, so the VM rests stopped rather than in the error status:
        // the failure is what ends the wait, not where the VM rests.
        virtualization.startError = makeVMLimitExceededError()
        let started = try await #require(throws: CommandError.self) {
            try await harness.core.start(.id(vm.id), recovery: false, consent: .none)
        }
        #expect(vm.status == .stopped)

        let ended = try await #require(throws: CommandError.self) { try await wait.joined() }
        #expect(ended == .operationFailed(verb: .wait, message: started.message(in: .log)))
    }

    @Test("A Suspend that fails ends the wait with the words its caller was told")
    func aSuspendFailureEndsTheWait() async throws {
        let virtualization = MockVirtualizationService()
        let session = MockSnapshotSession(guestState: .running)
        await session.setSaveError(
            NSError(
                domain: "VZErrorDomain", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The virtual machine's state could not be saved."]))
        virtualization.saveSession = session
        let clock = GatedEngineClock()
        let harness = makeHarness(virtualization: virtualization, clock: clock)
        let vm = harness.wired.register(name: "Unsaved", lifecycle: .running(sessionID: UUID()))

        let wait = try await armedWait(in: harness, on: vm.id, until: .stopped, clock: clock)
        let thrown = try await #require(throws: CommandError.self) {
            try await harness.core.suspend(.id(vm.id))
        }

        let ended = try await #require(throws: CommandError.self) { try await wait.joined() }
        #expect(ended == .operationFailed(verb: .wait, message: thrown.message(in: .log)))
    }

    @Test("A guest setup nobody awaits that fails transiently ends the wait with what its alert says")
    func aTransientSetupFailureEndsTheWait() async throws {
        let install = MockMacOSInstallService()
        install.installError = makeInstallVMLimitExceededError()
        let clock = GatedEngineClock()
        let harness = makeHarness(install: install, clock: clock)
        let vm = makeSetupPendingVM(in: harness)

        let wait = try await armedWait(in: harness, on: vm.id, until: .running, clock: clock)
        try await harness.core.start(.id(vm.id), recovery: false, consent: .none)
        try await vm.setupOperationTask?.joined()
        // Back where a retry starts: nothing about where it rests says it failed.
        #expect(vm.status == .initialBoot)

        let alert = try #require(harness.failures.first)
        let ended = try await #require(throws: CommandError.self) { try await wait.joined() }
        #expect(ended == .operationFailed(verb: .wait, message: alert.message(in: .app)))
    }

    @Test("A restore a group start runs that fails, resting the VM suspended again, ends the wait")
    func aGroupMembersRestoreFailureEndsTheWait() async throws {
        let virtualization = MockVirtualizationService()
        virtualization.restoreError = VirtualizationError.restoreFailed(
            underlying: NSError(domain: "test", code: 1))
        let clock = GatedEngineClock()
        let harness = makeHarness(virtualization: virtualization, clock: clock)
        let suspended = harness.wired.register(name: "Suspended", lifecycle: .suspended)
        try VMInstanceFixture.writeSaveFile(for: suspended)
        try harness.library.organization.createFolder(named: "Lab", members: [suspended.id])

        let wait = try await armedWait(in: harness, on: suspended.id, until: .running, clock: clock)
        let report = try await harness.core.groupAction(
            .start, on: VMGroupReference(.folder, named: "Lab"), timeout: nil, catchingUp: true)
        guard case .failed(let error)? = report.results.first?.outcome else {
            Issue.record("reported \(String(describing: report.results.first?.outcome))")
            return
        }
        #expect(suspended.status == .suspended)

        let ended = try await #require(throws: CommandError.self) { try await wait.joined() }
        #expect(ended == .operationFailed(verb: .wait, message: error.message(in: .log)))
    }

    @Test("A clone whose copy fails ends a wait on it with the copy's failure, not as a removal")
    func aCopyFailureEndsTheWaitOnTheClone() async throws {
        let clock = GatedEngineClock()
        let harness = makeHarness(clock: clock)
        let cloneError = VMStorageError.bundleAlreadyExists(URL(filePath: "/tmp/occupied.kernova"))
        let hold = DispatchSemaphore(value: 0)
        harness.storage.setCloneHold(hold)
        harness.storage.setCloneVMBundleError(cloneError)
        let source = harness.wired.register(name: "Source")
        let copy = try harness.core.beginClone(.id(source.id), outcome: .newMachine)

        let wait = try await armedWait(in: harness, on: copy.id, until: .stopped, clock: clock)
        hold.signal()

        let ended = try await #require(throws: CommandError.self) { try await wait.joined() }
        #expect(ended == .operationFailed(verb: .wait, message: cloneError.localizedDescription))
    }

    // MARK: - Other Endings

    @Test("A VM that leaves the library ends the wait as a removal")
    func aRemovedVMEndsTheWait() async throws {
        let clock = GatedEngineClock()
        let harness = makeHarness(clock: clock)
        let vm = harness.wired.register(name: "Doomed")

        let wait = try await armedWait(in: harness, on: vm.id, until: .running, clock: clock)
        try await harness.core.delete(.id(vm.id), permanently: false, alsoRemoving: [], consent: .all)

        let ended = try await #require(throws: CommandError.self) { try await wait.joined() }
        guard case .waitEnded(let summary, .running, .removed) = ended else {
            Issue.record("Expected a removal, got \(ended)")
            return
        }
        #expect(summary.id == vm.id)
    }

    @Test("Another VM failing and leaving the library ends nothing; the wait ends on its own VM")
    func anotherVMsEndingsAreNotThisWaits() async throws {
        let virtualization = MockVirtualizationService()
        let clock = GatedEngineClock()
        let harness = makeHarness(virtualization: virtualization, clock: clock)
        let alpha = harness.wired.register(name: "Alpha")
        let beta = harness.wired.register(name: "Beta")

        let wait = try await armedWait(in: harness, on: alpha.id, until: .running, clock: clock)
        virtualization.startError = VirtualizationError.noVirtualMachine
        _ = try? await harness.core.start(.id(beta.id), recovery: false, consent: .none)
        #expect(beta.status == .failed)
        try await harness.core.delete(.id(beta.id), permanently: false, alsoRemoving: [], consent: .all)
        virtualization.startError = nil
        try await harness.core.start(.id(alpha.id), recovery: false, consent: .none)

        let met = try await wait.joined()
        #expect(met.id == alpha.id)
        #expect(met.state.status == .running)
    }

    // MARK: - Stopped

    /// Whether a task has returned, read without awaiting it.
    @MainActor
    private final class Finished {
        var value = false
    }

    @Test("A power-off under an operation meets a wait for stopped only at rest")
    func aWaitForStoppedWaitsOutTheOperationAndTheRevert() async throws {
        let kinds: [VMNonBringUpKind] = [
            .pausing, .resuming, .saving, .capturingSnapshot(.live), .capturingSnapshot(.stopped),
            .deletingSnapshot, .attachingUSB(registryID: 1), .detachingUSB(deviceID: UUID()),
            .reconcilingMedia, .discardingSavedState, .deleting, .creatingStorageDisk,
            .removingStorageDisk, .creatingRemovableMedia, .copyingOut(.live), .copyingOut(.stopped),
        ]
        // The ones a guest can be asked to power off under.
        let stoppable = kinds.filter { $0.operationKind.declaration.toleratedSessionActions.contains(.requestStop) }
        try #require(!stoppable.isEmpty)
        for kind in stoppable {
            let clock = GatedEngineClock()
            let virtualization = SuspendingMockVirtualizationService()
            virtualization.shouldSuspendOnStart = false
            virtualization.shouldSuspendOnRevert = true
            let harness = WiredCommandCore.Scripted<SuspendingMockVirtualizationService>(
                WiredCommandCore(
                    virtualization: virtualization, usbAccessoryPassthrough: .available(MockUSBAccessoryService()),
                    preferences: preferences, clock: clock))
            let session = UUID()
            let live: VMLifecycle =
                kind == .resuming ? .livePaused(sessionID: session) : .running(sessionID: session)
            // A cold baseline, which the revert brings back stopped.
            let (vm, _, _) = try harness.wired.registerWithBaseline(baseline: .cold, lifecycle: live)
            let gate = GatedStep()
            let operation = try vm.activity.launch(kind) { _ in
                try await gate.pass()
                return .rest(.asStarted, ())
            }
            try await gate.waitUntilEntered()

            let finished = Finished()
            let wait = Task {
                defer { finished.value = true }
                return try await harness.core.wait(.id(vm.id), until: .stopped, timeout: 60)
            }
            try await clock.sleepRequested.wait { !clock.parked.isEmpty }
            // The guest powers off while the operation still holds the VM.
            vm.activity.deliverSessionEvent(.guestDidStop, from: session)
            #expect(vm.status == .stopped, "\(kind): the operation presents the rest")
            gate.release()
            try await operation.resolved()
            try await harness.virtualization.waitUntilSuspended()
            try #require(vm.isHeldByRevert, "\(kind)")
            #expect(!finished.value, "\(kind): the wait was met before the VM came to rest")

            harness.virtualization.resumeSuspended()
            let met = try await wait.joined()
            #expect(met.state.status == .stopped, "\(kind)")
            #expect(vm.lifecycle == .stopped, "\(kind)")
        }
    }

    /// Why Kernova can see no address for a guest, whatever the VM is doing.
    enum UnseenAddress: CaseIterable, Sendable {
        /// The network the guest joins assigns it.
        case bridged
        /// The guest has no network.
        case noNetwork
        /// This build cannot read the host's ARP table.
        case noTableAccess
        /// This build realizes NAT as the system's NAT, not an app-managed
        /// network.
        case systemNAT
    }

    @Test(
        "Waiting for an address refuses at once, naming why, where Kernova can see none for a running guest",
        arguments: UnseenAddress.allCases)
    func anAddressNoWaitCanSeeRefusesAtOnce(_ unseen: UnseenAddress) async throws {
        let clock = GatedEngineClock()
        let entitlements: EntitlementService =
            switch unseen {
            case .bridged, .noNetwork: .entitled
            case .noTableAccess:
                EntitlementService(hasVMNetworking: true, hasAccessoryAccess: true, hasTopologyObservation: false)
            case .systemNAT:
                EntitlementService(hasVMNetworking: false, hasAccessoryAccess: true, hasTopologyObservation: true)
            }
        let harness = Harness(
            WiredCommandCore(
                virtualization: MockVirtualizationService(), entitlements: entitlements, preferences: preferences,
                clock: clock))
        harness.vmnet.join(.common(.nat), on: "192.168.64.0")
        let vm = harness.wired.register(name: "Unseen", lifecycle: .running(sessionID: UUID())) {
            $0.networkEnabled = unseen != .noNetwork
            $0.networkMode = unseen == .bridged ? .bridged : .nat
            $0.macAddress = "aa:bb:cc:dd:ee:ff"
        }

        // Run to its first suspension in this turn: a wait that outlived its
        // first read has armed its deadline by then.
        let wait = Task.immediate { try await harness.core.wait(.id(vm.id), until: .address, timeout: 60) }
        guard clock.parked.isEmpty else {
            wait.cancel()
            Issue.record("The wait outlived its first read")
            return
        }
        let ended = try await #require(throws: CommandError.self) { try await wait.joined() }
        guard case .waitEnded(_, .address, .noAddressToWaitFor(let reason)) = ended else {
            Issue.record("Expected a refusal, got \(ended)")
            return
        }
        #expect(reason == (unseen == .bridged ? .bridged : .notObservable))
    }

    @Test("Waiting for an address ends as not running on a VM at rest, at once or once it rests, whatever held it")
    func anAddressWaitEndsWhenTheVMRests() async throws {
        for lifecycle in VMLifecycleFixtures.all where lifecycle != .removed {
            let clock = GatedEngineClock()
            let harness = makeHarness(clock: clock)
            harness.vmnet.join(.common(.nat), on: "192.168.64.0")
            let vm = harness.wired.register(name: "Resting") {
                $0.networkEnabled = true
                $0.networkMode = .nat
                $0.macAddress = "aa:bb:cc:dd:ee:ff"
            }
            if lifecycle == .suspended { try VMInstanceFixture.writeSaveFile(for: vm) }
            vm.activity.placeForTesting(lifecycle)

            // Run to its first suspension in this turn: a wait that outlived
            // its first read has armed its deadline by then. One live, or held
            // by an operation with nothing queued behind it, is waited
            // through until the VM rests.
            let wait = Task.immediate { try await harness.core.wait(.id(vm.id), until: .address, timeout: 60) }
            guard clock.parked.isEmpty == lifecycle.isAtRest else {
                wait.cancel()
                Issue.record("\(lifecycle): the wait \(lifecycle.isAtRest ? "outlived" : "ended at") its first read")
                continue
            }
            if !lifecycle.isAtRest { vm.activity.placeForTesting(.stopped) }

            let ended = try await #require(throws: CommandError.self, "\(lifecycle)") { try await wait.joined() }
            guard case .waitEnded(_, .address, .notRunning) = ended else {
                Issue.record("\(lifecycle): expected not running, got \(ended)")
                continue
            }
        }
    }

    @Test("The address of a VM another copy of Kernova holds reads as held there, not as not running")
    func anAddressReadOfAHeldVMSaysItIsHeld() async throws {
        let harness = makeHarness(clock: GatedEngineClock())
        harness.vmnet.join(.common(.nat), on: "192.168.64.0")
        let vm = harness.wired.register(name: "Elsewhere") {
            $0.networkEnabled = true
            $0.networkMode = .nat
            $0.macAddress = "aa:bb:cc:dd:ee:ff"
        }
        harness.wired.storage.files.holdElsewhere(vm.bundleURL)
        await harness.wired.library.catchUp(vm)

        // Read as not running, `kernova ip` exits 5 for a VM that may be
        // running in the other copy, where 6 says it is in use there.
        #expect(try harness.core.ipAddress(of: .id(vm.id)) == .heldByAnotherCopy)
    }

    @Test("Waiting for an address through a start queued behind the Ephemeral revert ends on its guest")
    func anAddressWaitWaitsThroughAStartQueuedBehindARevert() async throws {
        let clock = GatedEngineClock()
        let virtualization = SuspendingMockVirtualizationService()
        virtualization.shouldSuspendOnStart = false
        virtualization.shouldSuspendOnRevert = true
        let harness = WiredCommandCore.Scripted<SuspendingMockVirtualizationService>(
            WiredCommandCore(virtualization: virtualization, preferences: preferences, clock: clock))
        harness.vmnet.join(.common(.nat), on: "192.168.64.0")
        let session = UUID()
        let (vm, _, _) = try harness.wired.registerWithBaseline(lifecycle: .running(sessionID: session)) {
            $0.networkEnabled = true
            $0.networkMode = .nat
            $0.macAddress = "aa:bb:cc:dd:ee:ff"
        }
        // The guest powers off, and its return to the baseline holds the VM.
        vm.activity.deliverSessionEvent(.guestDidStop, from: session)
        try await harness.virtualization.waitUntilSuspended()
        try #require(vm.isHeldByRevert)
        // Run to its first suspension in this turn, so it is queued behind
        // the revert before anything else runs.
        let start = Task.immediate { @MainActor in
            try await harness.core.start(.id(vm.id), recovery: false, consent: .none)
        }
        try #require(vm.lifecycle.owed.map(\.work) == [.afterRestoration(.start(recovery: false))])

        harness.arpTable.setTable([
            .scripted("192.168.64.3", mac: "aa:bb:cc:dd:ee:ff", expiry: ARPEntry.freshExpiry)
        ])
        // The wait below reads and arms before the main actor is given up, so
        // the revert lands, the start runs and the guest is seen only after it
        // has started waiting.
        Task { @MainActor in
            harness.virtualization.resumeSuspended()
            _ = try? await start.joined()
            await harness.library.guestAddresses.readForTesting()
        }
        let met = try await harness.core.wait(.id(vm.id), until: .address, timeout: 60)
        #expect(met.state.address == .observed("192.168.64.3"))
    }

    @Test("Waiting for an address on a VM still starting waits until its guest is seen")
    func anAddressWaitWaitsThroughAStart() async throws {
        let clock = GatedEngineClock()
        let harness = WiredCommandCore.Scripted<SuspendingMockVirtualizationService>(
            WiredCommandCore(
                virtualization: SuspendingMockVirtualizationService(), preferences: preferences, clock: clock))
        harness.vmnet.join(.common(.nat), on: "192.168.64.0")
        let vm = harness.wired.register(name: "Booting") {
            $0.networkEnabled = true
            $0.networkMode = .nat
            $0.macAddress = "aa:bb:cc:dd:ee:ff"
        }
        let start = Task { try await harness.core.start(.id(vm.id), recovery: false, consent: .none) }
        try await harness.virtualization.waitUntilSuspended()
        try #require(vm.stateReport.operation == .starting)

        harness.arpTable.setTable([
            .scripted("192.168.64.3", mac: "aa:bb:cc:dd:ee:ff", expiry: ARPEntry.freshExpiry)
        ])
        // The wait below reads and arms before the main actor is given up, so
        // the guest comes up and is seen only after it has started waiting.
        Task { @MainActor in
            harness.virtualization.resumeSuspended()
            _ = try? await start.joined()
            await harness.library.guestAddresses.readForTesting()
        }
        let met = try await harness.core.wait(.id(vm.id), until: .address, timeout: 60)
        #expect(met.state.address == .observed("192.168.64.3"))
    }

    @Test("Waiting for the address of a VM restarting ends only on what the Mac sees of its new session")
    func anAddressWaitAcrossARestartEndsOnTheNewSession() async throws {
        let clock = GatedEngineClock()
        let harness = WiredCommandCore.Scripted<SuspendingMockVirtualizationService>(
            WiredCommandCore(
                virtualization: SuspendingMockVirtualizationService(), preferences: preferences, clock: clock))
        harness.vmnet.join(.common(.nat), on: "192.168.64.0")
        let vm = harness.wired.register(name: "Rebooting", lifecycle: .running(sessionID: UUID())) {
            $0.networkEnabled = true
            $0.networkMode = .nat
            $0.macAddress = "aa:bb:cc:dd:ee:ff"
        }
        harness.arpTable.setTable([
            .scripted("192.168.64.3", mac: "aa:bb:cc:dd:ee:ff", expiry: ARPEntry.freshExpiry)
        ])
        await harness.library.guestAddresses.readForTesting()
        try #require(harness.library.guestAddresses.reading(for: vm) == .observed("192.168.64.3"))

        let restart = Task {
            try await harness.core.restart(.id(vm.id), disposition: .graceful, timeout: 60, consent: .none)
        }
        try await harness.virtualization.waitUntilSuspended()
        try #require(vm.stateReport.operation == .starting)

        // The network's run ended with its last guest, taking the entry with
        // it, and the guest coming back up takes another lease.
        harness.arpTable.setTable([
            .scripted("192.168.64.4", mac: "aa:bb:cc:dd:ee:ff", expiry: ARPEntry.freshExpiry)
        ])
        // The wait below reads and arms before the main actor is given up, so
        // the guest comes up and is seen only after it has started waiting.
        Task { @MainActor in
            harness.virtualization.resumeSuspended()
            _ = try? await restart.joined()
            await harness.library.guestAddresses.readForTesting()
        }
        let met = try await harness.core.wait(.id(vm.id), until: .address, timeout: 60)
        #expect(met.state.address == .observed("192.168.64.4"))
    }

    // MARK: - The Agent

    @Test("Only an agent connected and current ends a wait for the agent")
    func onlyACurrentAgentEndsTheAgentWait() {
        #expect(AgentStatus.agent(.current(version: "2.0")).endsAWaitForTheAgent)
        let others: [AgentStatus] = [
            .waiting, .agent(.connected(version: "2.0")),
            .agent(.outdated(installed: "1.0", bundled: "2.0")),
            .agent(.reinstallNeeded(installed: "1.0", bundled: "2.0", reason: .launchRefused)),
            .agent(.updating(installed: "1.0", bundled: "2.0")), .agent(.disconnected(last: "2.0")),
        ]
        for status in others {
            #expect(!status.endsAWaitForTheAgent, "\(status)")
        }
    }
}
