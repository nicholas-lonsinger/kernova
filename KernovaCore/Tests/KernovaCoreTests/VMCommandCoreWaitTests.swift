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
    private func armedWait<Virtualization>(
        in harness: WiredCommandCore.Scripted<Virtualization>, on id: UUID, until condition: WaitCondition,
        clock: GatedEngineClock
    ) async throws -> Task<VMInfo, any Error> {
        let wait = Task { try await harness.core.wait(.id(id), until: condition, timeout: 60) }
        try await clock.sleepRequested.wait { !clock.parked.isEmpty }
        return wait
    }

    /// An install-pending macOS VM: its start dispatches the setup and returns,
    /// so whatever happens next has no caller waiting on it.
    private func makeSetupPendingVM(in harness: Harness) -> VMInstance {
        harness.wired.register(name: "Fresh", phase: .initialBoot, guestOS: .macOS) {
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
        #expect(vm.status == .error)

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
        virtualization.saveError = NSError(
            domain: "VZErrorDomain", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "The virtual machine's state could not be saved."])
        let clock = GatedEngineClock()
        let harness = makeHarness(virtualization: virtualization, clock: clock)
        let vm = harness.wired.register(name: "Unsaved", phase: .running(sessionID: UUID()))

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
        let suspended = harness.wired.register(name: "Suspended", phase: .suspended)
        try VMInstanceFixture.writeSaveFile(for: suspended)
        try harness.library.organization.createFolder(named: "Lab", members: [suspended.id])

        let wait = try await armedWait(in: harness, on: suspended.id, until: .running, clock: clock)
        let report = try await harness.core.groupAction(.start, on: VMGroupReference(.folder, named: "Lab"))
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
        #expect(beta.status == .error)
        try await harness.core.delete(.id(beta.id), permanently: false, alsoRemoving: [], consent: .all)
        virtualization.startError = nil
        try await harness.core.start(.id(alpha.id), recovery: false, consent: .none)

        let met = try await wait.joined()
        #expect(met.id == alpha.id)
        #expect(met.status == .runtime(.running))
    }

    @Test(
        "Waiting for an address refuses at once where Kernova can see none, naming why",
        arguments: [
            (mode: VMNetworkMode.bridged, absence: GuestAddressAbsence.externallyAssigned),
            (mode: VMNetworkMode.nat, absence: GuestAddressAbsence.unavailable),
        ])
    func anAddressNoWaitCanSeeRefusesAtOnce(_ c: (mode: VMNetworkMode, absence: GuestAddressAbsence)) async throws {
        let clock = GatedEngineClock()
        let harness = makeHarness(clock: clock)
        let vm = harness.wired.register(name: "Unseen") {
            $0.networkEnabled = true
            $0.networkMode = c.mode
        }

        let wait = Task { try await harness.core.wait(.id(vm.id), until: .address, timeout: 60) }
        let ended = try await #require(throws: CommandError.self) { try await wait.joined() }
        guard case .waitEnded(_, .address, .noAddressToWaitFor(let absence)) = ended else {
            Issue.record("Expected a refusal, got \(ended)")
            return
        }
        #expect(absence == c.absence)
        // At once: no deadline was ever armed.
        #expect(clock.parked.isEmpty)
    }

    // MARK: - Waiting for an Address

    private typealias AddressHarness = WiredCommandCore.Scripted<SuspendingMockVirtualizationService>

    /// The MAC address every guest these tests watch for joins its network
    /// with.
    private static let guestMAC = "aa:bb:cc:dd:ee:ff"

    /// A harness whose VMs' NAT network is materialized on 192.168.64.0/24,
    /// over a virtualization service that parks each start until released.
    private func makeAddressHarness(clock: GatedEngineClock) -> AddressHarness {
        let harness = AddressHarness(
            WiredCommandCore(
                virtualization: SuspendingMockVirtualizationService(), preferences: preferences, clock: clock))
        harness.vmnet.join(.common(.nat), on: "192.168.64.0")
        return harness
    }

    /// Puts a VM on NAT, joining it with ``guestMAC``.
    private static func onNAT(_ config: inout VMConfiguration) {
        config.networkEnabled = true
        config.networkMode = .nat
        config.macAddress = guestMAC
    }

    /// The host's table holding a fresh entry for ``guestMAC`` at `address`.
    private static func leased(_ address: String) -> [ARPEntry] {
        [.scripted(address, mac: guestMAC, expiry: ARPEntry.freshExpiry)]
    }

    @Test("Waiting for an address on a VM still starting waits until its guest is seen")
    func anAddressWaitWaitsThroughAStart() async throws {
        let clock = GatedEngineClock()
        let harness = makeAddressHarness(clock: clock)
        let vm = harness.wired.register(name: "Booting", mutate: Self.onNAT)
        let start = Task { try await harness.core.start(.id(vm.id), recovery: false, consent: .none) }
        try await harness.virtualization.waitUntilSuspended()
        try #require(vm.status == .starting)

        harness.arpTable.setTable(Self.leased("192.168.64.3"))
        // The wait below reads and arms before the main actor is given up, so
        // the guest comes up and is seen only after it has started waiting.
        Task { @MainActor in
            harness.virtualization.resumeSuspended()
            _ = try? await start.joined()
            await harness.library.guestAddresses.readForTesting()
        }
        let met = try await harness.core.wait(.id(vm.id), until: .address, timeout: 60)
        #expect(met.ipAddress == .observed("192.168.64.3"))
    }

    @Test("Waiting for the address of a VM restarting ends only on what the Mac sees of its new session")
    func anAddressWaitAcrossARestartEndsOnTheNewSession() async throws {
        let clock = GatedEngineClock()
        let harness = makeAddressHarness(clock: clock)
        let vm = harness.wired.register(name: "Rebooting", phase: .running(sessionID: UUID()), mutate: Self.onNAT)
        harness.arpTable.setTable(Self.leased("192.168.64.3"))
        await harness.library.guestAddresses.readForTesting()
        try #require(harness.library.guestAddresses.address(for: vm) == .observed("192.168.64.3"))

        let restart = Task {
            try await harness.core.restart(.id(vm.id), disposition: .graceful, timeout: 60, consent: .none)
        }
        try await harness.virtualization.waitUntilSuspended()
        try #require(vm.status == .starting)

        // The network's run ended with its last guest, taking the entry with
        // it, and the guest coming back up takes another lease.
        harness.arpTable.setTable(Self.leased("192.168.64.4"))
        // The wait below reads and arms before the main actor is given up, so
        // the guest comes up and is seen only after it has started waiting.
        Task { @MainActor in
            harness.virtualization.resumeSuspended()
            _ = try? await restart.joined()
            await harness.library.guestAddresses.readForTesting()
        }
        let met = try await harness.core.wait(.id(vm.id), until: .address, timeout: 60)
        #expect(met.ipAddress == .observed("192.168.64.4"))
    }

    // MARK: - A Start Owed but Not Yet Begun

    /// How a VM is owed a start that nothing has begun bringing up yet.
    enum OwedStart: CaseIterable, Sendable {
        /// A Start sent while an Ephemeral Mode VM returns to its baseline,
        /// queued behind that revert.
        case startBehindTheBaselineRevert
        /// A restart whose session ended while another operation held the
        /// VM: its boot waits for that operation to end.
        case restartBootBehindAnOperation
        /// The launch pass's turn on a VM marked to start automatically, which
        /// waits out the operation holding it.
        case launchTurnBehindAnOperation
        /// A VM created to start once its files are written, still being
        /// written.
        case newVMStartingOnceWritten
    }

    /// An Ephemeral Mode VM on NAT whose session powered off, its return to a
    /// cold baseline parked in flight.
    private func makeVMReturningToItsBaseline(in harness: AddressHarness) async throws -> VMInstance {
        let baseline = VMSnapshot(
            name: "Clean", createdAt: Date(timeIntervalSince1970: 1_700_000_000), kind: .cold, macAddress: nil)
        let session = UUID()
        let vm = harness.wired.register(
            name: "Throwaway", snapshots: [baseline], hostState: .ephemeral(baseline: baseline.id),
            mutate: Self.onNAT)
        // What the snapshot's own config.json holds, so the revert reads it
        // back and the start after it finds the baseline readable.
        harness.machineFiles.setCapturedConfiguration(vm.configuration, for: baseline.id)
        harness.storage.files.setSnapshotConfiguration(vm.configuration, id: baseline.id, at: vm.bundleURL)
        vm.activity.refreshFromBundle()
        vm.activity.placeForTesting(.running(sessionID: session))
        harness.virtualization.shouldSuspendOnRevert = true
        vm.activity.deliverSessionEvent(.guestDidStop, from: session)
        try await harness.virtualization.waitUntilSuspended()
        try #require(vm.isHeldByRevert)
        return vm
    }

    /// Owes a start to a VM on NAT the way `owed` names, answering the VM's
    /// identifier and what lets the start be decided and waits out the
    /// bring-up it leads to.
    private func owe(
        _ owed: OwedStart, in harness: AddressHarness
    ) async throws -> (id: UUID, release: @MainActor () async -> Void) {
        harness.virtualization.shouldSuspendOnStart = false
        switch owed {
        case .startBehindTheBaselineRevert:
            let vm = try await makeVMReturningToItsBaseline(in: harness)
            let start = Task.immediate { @MainActor in
                try await harness.core.start(.id(vm.id), recovery: false, consent: .none)
            }
            try #require(vm.activity.queuedFollowUpCountForTesting == 1)
            return (
                vm.id,
                {
                    harness.virtualization.resumeSuspended()
                    _ = try? await start.joined()
                }
            )
        case .restartBootBehindAnOperation:
            let vm = harness.wired.register(name: "Rebooting", phase: .running(sessionID: UUID()), mutate: Self.onNAT)
            let holding = GatedStep()
            try vm.activity.launch(.deletingSnapshot) { _ in
                try await holding.pass()
                return .rest(.asStarted, ())
            }
            // The guest honours the shutdown at once, ending the session
            // while the operation still holds the VM.
            let restart = Task { @MainActor in
                try await harness.core.restart(.id(vm.id), disposition: .graceful, timeout: nil, consent: .none)
            }
            try await waitForChange { vm.activity.liveSessionID == nil }
            try #require(vm.phase.operation?.kind == .deletingSnapshot)
            return (
                vm.id,
                {
                    holding.release()
                    _ = try? await restart.joined()
                }
            )
        case .launchTurnBehindAnOperation:
            let vm = harness.wired.register(
                name: "Server", hostState: VMHostState(startsAutomaticallyOnLaunch: true), mutate: Self.onNAT)
            let holding = GatedStep()
            try vm.activity.launch(.deletingSnapshot) { _ in
                try await holding.pass()
                return .rest(.asStarted, ())
            }
            let pass = Task.immediate { @MainActor in
                await harness.core.startVMsMarkedToStartAutomatically([vm.id])
            }
            try #require(vm.activity.queuedFollowUpCountForTesting == 1)
            return (
                vm.id,
                {
                    holding.release()
                    _ = await pass.value
                }
            )
        case .newVMStartingOnceWritten:
            var configuration = VMInstanceFixture.makeConfiguration(name: "Fresh", guestOS: .linux)
            Self.onNAT(&configuration)
            let created = try harness.core.create(
                configuration: configuration, diskSizeInGB: 8, startAfterCreate: true, guestAccountPassword: nil)
            let arrival = try #require(harness.library.entries.first { $0.id == created.id }?.arrival)
            return (
                created.id,
                {
                    guard let vm = try? await arrival.settled.value else { return }
                    // The adoption step admitted the start; its bring-up may
                    // still hold the VM.
                    _ = try? await vm.phase.operation?.outcome.value()
                }
            )
        }
    }

    @Test(
        "Waiting for an address while a start is owed but not yet begun waits for the guest it brings up",
        arguments: OwedStart.allCases)
    func anAddressWaitWaitsThroughAnOwedStart(_ owed: OwedStart) async throws {
        let clock = GatedEngineClock()
        let harness = makeAddressHarness(clock: clock)
        let (id, release) = try await owe(owed, in: harness)
        try #require(try harness.core.info(.id(id)).ipAddress == .notObserved)

        let wait = try await armedWait(in: harness, on: id, until: .address, clock: clock)
        harness.arpTable.setTable(Self.leased("192.168.64.3"))
        await release()
        await harness.library.guestAddresses.readForTesting()

        let met = try await wait.joined()
        #expect(met.ipAddress == .observed("192.168.64.3"))
        #expect(met.status == .runtime(.running))
    }

    @Test("A start owed behind a baseline revert that fails is refused, and that ends the wait as having no address")
    func anAddressWaitEndsWhenTheOwedStartIsRefused() async throws {
        let clock = GatedEngineClock()
        let harness = makeAddressHarness(clock: clock)
        harness.virtualization.shouldSuspendOnStart = false
        let vm = try await makeVMReturningToItsBaseline(in: harness)
        let start = Task.immediate { @MainActor in
            try await harness.core.start(.id(vm.id), recovery: false, consent: .none)
        }
        try #require(vm.activity.queuedFollowUpCountForTesting == 1)

        let wait = try await armedWait(in: harness, on: vm.id, until: .address, clock: clock)
        harness.virtualization.revertError = NSError(domain: "test", code: 1)
        harness.virtualization.resumeSuspended()

        let ended = try await #require(throws: CommandError.self) { try await wait.joined() }
        guard case .waitEnded(_, .address, .noAddressToWaitFor(.unavailable)) = ended else {
            Issue.record("Expected no address to wait for, got \(ended)")
            return
        }
        if case .success = await start.result { Issue.record("The start behind a failed revert ran") }
    }

    // MARK: - A Group Start's Later Members

    /// A door a group start comes in by. AppleScript's and the app's Start All
    /// reach the same ``VMCommandCore/groupAction(_:on:)`` from KernovaUI and
    /// a view model this harness doesn't build.
    enum GroupStartDoor: CaseIterable, Sendable {
        /// `kernova start --folder`, through the command router.
        case commandLine
        /// Shortcuts' group action, through the intent gateway.
        case shortcuts
        /// The start of the VMs set to start when Kernova opens.
        case launch
    }

    /// Two VMs on NAT that a group start begun by `door` takes in turn — the
    /// second joining with ``guestMAC`` — answered once the first one's
    /// bring-up is parked, with the task running the start.
    private func startTwoInTurn(
        by door: GroupStartDoor, in harness: AddressHarness
    ) async throws -> (first: VMInstance, second: VMInstance, run: Task<Void, any Error>) {
        let marked = VMHostState(startsAutomaticallyOnLaunch: door == .launch)
        let first = harness.wired.register(name: "First", hostState: marked) {
            Self.onNAT(&$0)
            $0.macAddress = "aa:bb:cc:dd:ee:01"
        }
        let second = harness.wired.register(name: "Second", hostState: marked, mutate: Self.onNAT)
        let lab = VMGroupReference(.folder, named: "Lab")
        if door != .launch {
            try harness.library.organization.createFolder(named: "Lab", members: [first.id, second.id])
        }
        let run: Task<Void, any Error>
        switch door {
        case .commandLine:
            let router = VMCommandEnvelopeRouter(commands: harness.core)
            run = Task { _ = await router.respond(to: VMCommandRequest(verb: .groupAction(.start, group: lab))) }
        case .shortcuts:
            let gateway = VMIntentGateway(
                commands: harness.core, readiness: LibraryReadiness(awaitReady: {}), index: MockVMEntityIndex(),
                record: makeTestIndexRecord())
            run = Task { _ = try await gateway.groupAction(.start, on: lab) }
        case .launch:
            run = Task { _ = await harness.core.startVMsMarkedToStartAutomatically([first.id, second.id]) }
        }
        try await harness.virtualization.waitUntilSuspended()
        try #require(first.status == .starting)
        try #require(second.status == .stopped)
        return (first, second, run)
    }

    @Test(
        "Waiting for the address of a group start's later member, while an earlier one starts, waits for its guest",
        arguments: GroupStartDoor.allCases)
    func anAddressWaitOnALaterGroupMemberWaitsForIt(_ door: GroupStartDoor) async throws {
        let clock = GatedEngineClock()
        let harness = makeAddressHarness(clock: clock)
        let (_, second, run) = try await startTwoInTurn(by: door, in: harness)
        try #require(try harness.core.info(.id(second.id)).ipAddress == .notObserved)

        let wait = try await armedWait(in: harness, on: second.id, until: .address, clock: clock)
        harness.virtualization.shouldSuspendOnStart = false
        harness.arpTable.setTable(Self.leased("192.168.64.3"))
        harness.virtualization.resumeSuspended()
        _ = await run.result
        await harness.library.guestAddresses.readForTesting()

        let met = try await wait.joined()
        #expect(met.ipAddress == .observed("192.168.64.3"))
        #expect(met.status == .runtime(.running))
    }

    @Test("A group start its caller cancels before a later member's turn ends a wait for that member's address")
    func anAddressWaitOnAGroupMemberEndsWithTheRunThatPassesItOver() async throws {
        let clock = GatedEngineClock()
        let harness = makeAddressHarness(clock: clock)
        let (_, second, run) = try await startTwoInTurn(by: .commandLine, in: harness)
        try #require(try harness.core.info(.id(second.id)).ipAddress == .notObserved)

        let wait = try await armedWait(in: harness, on: second.id, until: .address, clock: clock)
        // The client hangs up: the run lets the first member finish and
        // passes over the second.
        run.cancel()
        harness.virtualization.resumeSuspended()

        let ended = try await #require(throws: CommandError.self) { try await wait.joined() }
        guard case .waitEnded(_, .address, .noAddressToWaitFor(.unavailable)) = ended else {
            Issue.record("Expected no address to wait for, got \(ended)")
            return
        }
        _ = await run.result
        #expect(second.status == .stopped)
    }

    // MARK: - The Agent

    @Test("Only an agent connected and current ends a wait for the agent")
    func onlyACurrentAgentEndsTheAgentWait() {
        #expect(AgentStatus.agent(.current(version: "2.0")).endsAWaitForTheAgent)
        let others: [AgentStatus] = [
            .waiting, .connecting(expected: "2.0"), .agent(.connected(version: "2.0")),
            .agent(.outdated(installed: "1.0", bundled: "2.0")),
            .agent(.reinstallNeeded(installed: "1.0", bundled: "2.0", reason: .launchRefused)),
            .agent(.updating(installed: "1.0", bundled: "2.0")), .agent(.unresponsive(version: "2.0")),
            .agent(.expectedMissing(expected: "2.0")), .agent(.disconnected(last: "2.0")),
        ]
        for status in others {
            #expect(!status.endsAWaitForTheAgent, "\(status)")
        }
    }
}
