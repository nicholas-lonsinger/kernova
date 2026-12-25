import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// The unsettled-session marker (``VMHostState/hasUnsettledSession``): what
/// sets it, what settles it, and the one rule a session found ended unsettled
/// answers to — an Ephemeral VM's baseline revert, which every request
/// carrying the guest's files forward waits out — and how a session
/// Virtualization stopped with an error is told, however it settles.
@Suite("Ephemeral Session Settlement Tests", .serialized, .caseScoped)
@MainActor
struct EphemeralSessionSettlementTests {
    private let preferences = makeTestPreferences()

    private struct Probe: Error {}

    // MARK: - Setting

    @Test("A start marks the session unsettled before the guest starts, from the disks or the slot")
    func startMarksTheSessionFirst() async throws {
        let virtualization = FakeVMEngine()
        let harness = WiredCommandCore(virtualization: virtualization, preferences: preferences)
        let (cold, _, _) = try harness.registerWithBaseline(ephemeral: false)
        var unsettledAsGuestExecuted: [Bool] = []
        virtualization.whenGuestExecutes = { unsettledAsGuestExecuted.append(cold.hostState.hasUnsettledSession) }
        try await harness.core.start(.id(cold.id), recovery: false, consent: .none)
        #expect(virtualization.lastStartRoute == .coldBoot)
        #expect(unsettledAsGuestExecuted == [true])

        let other = WiredCommandCore(virtualization: virtualization, preferences: preferences)
        let (suspended, _, _) = try other.registerWithBaseline(ephemeral: false, lifecycle: .suspended)
        #expect(!suspended.hostState.hasUnsettledSession)
        virtualization.whenGuestExecutes = {
            unsettledAsGuestExecuted.append(suspended.hostState.hasUnsettledSession)
        }
        try await other.core.resume(.id(suspended.id), consent: .none)
        #expect(virtualization.lastStartRoute == .restoredSavedState)
        #expect(unsettledAsGuestExecuted == [true, true])
    }

    // MARK: - A session stopped with an error

    /// An error as Virtualization stops a session with one.
    private static let stopError = NSError(
        domain: "VZErrorDomain", code: 1,
        userInfo: [
            NSLocalizedDescriptionKey:
                "Internal Virtualization error. The virtual machine stopped unexpectedly."
        ])

    /// What records each failure alert `harness`'s library raises.
    private func recordingAlerts(of harness: WiredCommandCore) -> MockLibraryFailureSink {
        let alerts = MockLibraryFailureSink()
        alerts.listen(to: harness.library)
        return alerts
    }

    /// Where a VM's session ending with an error leaves it.
    enum CrashedVM: CaseIterable, Sendable {
        /// Not in Ephemeral Mode: stopped.
        case notEphemeral
        /// Back at a cold baseline: stopped.
        case coldBaseline
        /// Back at a warm baseline: suspended.
        case warmBaseline
    }

    @Test(
        "A session Virtualization stops with an error raises one alert and ends a wait with its message, wherever the VM rests",
        arguments: CrashedVM.allCases)
    func sessionStoppedWithErrorIsToldOnce(vm: CrashedVM) async throws {
        let virtualization = FakeVMEngine()
        let clock = GatedEngineClock()
        let harness = WiredCommandCore(virtualization: virtualization, preferences: preferences, clock: clock)
        let alerts = recordingAlerts(of: harness)
        let session = UUID()
        let (instance, baseline, _) = try harness.registerWithBaseline(
            baseline: vm == .warmBaseline ? .warm : .cold, ephemeral: vm != .notEphemeral,
            lifecycle: .running(sessionID: session))
        // Waiting for the stop a cold baseline rests at, armed once its
        // deadline is parked.
        let wait = Task { try await harness.core.wait(.id(instance.id), until: .stopped, timeout: 60) }
        try await clock.sleepRequested.wait { !clock.parked.isEmpty }

        instance.activity.deliverSessionEvent(.didStopWithError(Self.stopError), from: session)
        try await harness.library.waitForRevertsToSettle()

        let message = "Internal Virtualization error. The virtual machine stopped unexpectedly."
        // Settled where it rests, owed nothing, and holding the crash's record
        // — the baseline revert that settles the session's end keeps it.
        var settled: VMLifecycle = vm == .warmBaseline ? .suspended : .stopped
        settled.failure = instance.lifecycle.failure
        #expect(instance.lifecycle == settled)
        #expect(instance.failure == VMFailureReport.titled(.stoppedWithError, message))
        switch vm {
        case .notEphemeral:
            #expect(harness.machineFiles.restoredSnapshotIDs.isEmpty)
        case .coldBaseline, .warmBaseline:
            #expect(harness.machineFiles.restoredSnapshotIDs == [baseline.id])
        }
        #expect(alerts.errors == [message])
        #expect(alerts.errorTitles == ["\u{201C}Throwaway\u{201D} Stopped Because of an Error"])
        if case .vm(let subject)? = alerts.errorSubject {
            #expect(subject === instance)
        } else {
            Issue.record("The alert was about \(String(describing: alerts.errorSubject))")
        }

        // A crash is not the stop being waited for, even where the VM rests
        // stopped.
        let ended = try await #require(throws: CommandError.self) { try await wait.joined() }
        #expect(ended == .operationFailed(verb: .wait, message: message))
    }

    // MARK: - Restart

    /// How the session a Restart waits on ends.
    enum RestartedSessionEnd: CaseIterable, Sendable {
        case shutdownAsked, guestShutsItselfDown, guestFails
    }

    @Test(
        "A Restart keeps an Ephemeral VM's session and boots it, however the session it waits on ends",
        arguments: RestartedSessionEnd.allCases)
    func restartKeepsTheSession(end: RestartedSessionEnd) async throws {
        let virtualization = FakeVMEngine()
        virtualization.guestIgnoresShutdownRequest = end != .shutdownAsked
        let harness = WiredCommandCore(virtualization: virtualization, preferences: preferences)
        let session = UUID()
        let (instance, _, _) = try harness.registerWithBaseline(lifecycle: .running(sessionID: session))

        let restart = Task { @MainActor in
            try await harness.core.restart(.id(instance.id), disposition: .graceful, timeout: nil, consent: .none)
        }
        try await virtualization.stopRequested.wait { virtualization.stopCallCount == 1 }
        switch end {
        case .shutdownAsked:
            break
        case .guestShutsItselfDown:
            instance.activity.deliverSessionEvent(.guestDidStop, from: session)
        case .guestFails:
            instance.activity.deliverSessionEvent(.didStopWithError(Probe()), from: session)
        }
        _ = try await restart.joined()

        #expect(harness.machineFiles.restoredSnapshotIDs.isEmpty)
        // The disks the session left, booted cold — not the baseline's saved
        // state a revert installs.
        #expect(virtualization.lastStartRoute == .coldBoot)
        #expect(instance.status == .running)
        // Carried into the session the boot brought up, whose end settles it.
        #expect(instance.hostState.hasUnsettledSession)
    }

    @Test("A Force Restart keeps an Ephemeral VM's session and boots it, as its prompt says, with no revert")
    func forceRestartKeepsTheSession() async throws {
        let virtualization = FakeVMEngine()
        let harness = WiredCommandCore(virtualization: virtualization, preferences: preferences)
        let (instance, baseline, _) = try harness.registerWithBaseline(lifecycle: .running(sessionID: UUID()))
        let message = VMCommandCore.forceRestartPrompt(instance).message
        #expect(
            message.hasSuffix(
                " It is ephemeral, and a restart keeps its session rather than returning it to "
                    + "\u{201C}\(baseline.name)\u{201D}."))
        #expect(VMCommandCore.restartAnywayPrompt(instance).message.hasSuffix(String(message.suffix(60))))

        try await harness.core.restart(
            .id(instance.id), disposition: .force, timeout: nil, consent: Consent([.forceRestart]))

        #expect(virtualization.forceStopCallCount == 1)
        #expect(harness.machineFiles.restoredSnapshotIDs.isEmpty)
        #expect(virtualization.lastStartRoute == .coldBoot)
        #expect(instance.status == .running)
        #expect(instance.hostState.hasUnsettledSession)
    }

    // MARK: - A fresh lock take

    @Test("A start finding an Ephemeral VM's session unsettled reverts it first, then starts on the baseline")
    func startOnAnUnsettledVMRevertsFirst() async throws {
        let virtualization = FakeVMEngine()
        let harness = WiredCommandCore(virtualization: virtualization, preferences: preferences)
        let (instance, baseline, _) = try harness.registerWithBaseline(unsettled: true)

        try await harness.core.start(.id(instance.id), recovery: false, consent: .none)

        #expect(harness.machineFiles.restoredSnapshotIDs == [baseline.id])
        #expect(virtualization.startCallCount == 1)
        #expect(virtualization.lastStartRoute == .restoredSavedState)
        #expect(instance.status == .running)
    }

    @Test("A start whose owed revert fails is refused, booting nothing")
    func failedOwedRevertRefusesTheStart() async throws {
        let virtualization = FakeVMEngine()
        let harness = WiredCommandCore(virtualization: virtualization, preferences: preferences)
        harness.machineFiles.setStageRestoreError(VMSnapshotError.snapshotMissingSavedState)
        let (instance, baseline, _) = try harness.registerWithBaseline(unsettled: true)

        await #expect {
            try await harness.core.start(.id(instance.id), recovery: false, consent: .none)
        } throws: { error in
            guard case .operationFailed(.start, let message, _, _) = error as? CommandError else {
                return false
            }
            return message.contains(baseline.name)
        }

        #expect(virtualization.startCallCount == 0)
        #expect(!instance.hasLiveVirtualMachine)
        #expect(instance.hostState.hasUnsettledSession)
    }

    @Test("A start owing the revert, of a VM whose bundle holds a symbolic link, is refused before the revert")
    func linkedStartIsRefusedBeforeTheOwedRevert() async throws {
        let virtualization = FakeVMEngine()
        let harness = WiredCommandCore(virtualization: virtualization, preferences: preferences)
        let (instance, _, _) = try harness.registerWithBaseline(unsettled: true)
        try VMInstanceFixture.linkDiskImage(of: instance)

        await #expect(throws: CommandError.self) {
            try await harness.core.start(.id(instance.id), recovery: false, consent: .none)
        }
        try await harness.library.waitForRevertsToSettle()

        #expect(harness.machineFiles.restoredSnapshotIDs.isEmpty)
        #expect(virtualization.startCallCount == 0)
        #expect(instance.status == .stopped)
        #expect(instance.hostState.hasUnsettledSession)
    }

    @Test("A live revert that would resume a VM whose bundle holds a symbolic link is refused before the revert")
    func linkedRevertAndResumeIsRefusedBeforeTheRevert() async throws {
        let virtualization = FakeVMEngine()
        let harness = WiredCommandCore(virtualization: virtualization, preferences: preferences)
        let (instance, _, other) = try harness.registerWithBaseline(
            other: .warm, lifecycle: .running(sessionID: UUID()))
        try VMInstanceFixture.linkDiskImage(of: instance)

        await #expect(throws: CommandError.self) {
            try await harness.core.revertToSnapshot(.id(instance.id), snapshot: other.id, consent: .all)
        }

        #expect(harness.machineFiles.restoredSnapshotIDs.isEmpty)
        #expect(instance.status == .running)
    }

    // MARK: - Waiting

    @Test("A live Exact Copy arrives settled")
    func liveExactCopyArrivesSettled() async throws {
        let harness = WiredCommandCore(preferences: preferences)
        let (instance, _, _) = try harness.registerWithBaseline(lifecycle: .running(sessionID: UUID()))
        #expect(instance.hostState.hasUnsettledSession)

        let summary = try await harness.core.clone(
            .id(instance.id), outcome: .exactCopy, waitForOutcome: true)

        let clone = try #require(harness.library.instances.first { $0.id == summary.id })
        #expect(!clone.hostState.hasUnsettledSession)
        #expect(instance.hostState.hasUnsettledSession)
    }

    /// How the baseline revert a request meets in flight was started.
    enum RevertStart: CaseIterable, Sendable { case powerOff, stoppingSuspended }

    /// A request carrying the guest's files forward.
    enum Request: CaseIterable, Sendable { case start, resume, takeSnapshot }

    @Test(
        "A request carrying the guest's files forward waits out a baseline revert in flight, however it started",
        arguments: RevertStart.allCases, Request.allCases)
    func requestWaitsOutARevertInFlight(started: RevertStart, request: Request) async throws {
        let harness = WiredCommandCore(preferences: preferences)
        harness.machineFiles.holdStageRestore()
        let session = UUID()
        let (instance, _, _) = try harness.registerWithBaseline(
            lifecycle: started == .powerOff ? .running(sessionID: session) : .suspended)

        let stop: Task<Void, any Error>?
        switch started {
        case .powerOff:
            instance.activity.deliverSessionEvent(.guestDidStop, from: session)
            stop = nil
        case .stoppingSuspended:
            stop = Task { @MainActor in
                try await harness.core.stop(
                    .id(instance.id), disposition: .force, consent: .all, timeout: nil)
            }
        }
        try await harness.machineFiles.waitUntilStagingRestore()
        #expect(instance.isHeldByRevert)

        // Run to its first suspension in this turn, so what it queued is read
        // before the revert can land.
        let asked = Task.immediate { @MainActor in
            switch request {
            case .start:
                try await harness.core.start(.id(instance.id), recovery: false, consent: .none)
            case .resume:
                try await harness.core.resume(.id(instance.id), consent: .none)
            case .takeSnapshot:
                _ = try await harness.core.takeSnapshot(
                    .id(instance.id), name: "After", notes: "", asEphemeralBaseline: false)
            }
        }
        // Waiting behind the revert: queued, and nothing run.
        #expect(instance.lifecycle.owed.count == 1)
        #expect(instance.isHeldByRevert)

        harness.machineFiles.releaseStageRestore()
        try await stop?.joined()
        try await asked.joined()

        #expect(instance.lifecycle.owed.isEmpty)
        switch request {
        case .start, .resume: #expect(instance.status == .running)
        case .takeSnapshot: #expect(instance.snapshotManifest.snapshots.count == 3)
        }
    }

    // MARK: - Turning the mode on

    @Test(
        "Turning the mode on asks first in any state, and writes nothing unasked",
        arguments: [VMLifecycle.stopped, .running(sessionID: UUID()), .suspended])
    func enablingAsks(lifecycle: VMLifecycle) throws {
        let harness = WiredCommandCore(preferences: preferences)
        let (instance, baseline, _) = try harness.registerWithBaseline(ephemeral: false, lifecycle: lifecycle)

        #expect {
            try harness.core.setConfiguration(
                .id(instance.id), assignments: [VMConfigurationKeyRegistry.ephemeral.assigning(true)],
                consent: .none)
        } throws: { error in
            guard case .confirmationRequired(let prompt) = error as? CommandError else { return false }
            return prompt.kind == .setEphemeralBaseline && prompt.message.contains(baseline.name)
                && prompt.title.contains(instance.name)
        }

        #expect(!instance.hostState.ephemeralModeEnabled)
    }

    @Test("Changing the baseline asks first, and confirmed moves it and reverts nothing now")
    func baselineChangeAsks() throws {
        let virtualization = FakeVMEngine()
        let harness = WiredCommandCore(virtualization: virtualization, preferences: preferences)
        let (instance, baseline, other) = try harness.registerWithBaseline()
        let change = [VMConfigurationKeyRegistry.ephemeralBaseline.assigning(other.id.uuidString)]

        #expect {
            try harness.core.setConfiguration(.id(instance.id), assignments: change, consent: .none)
        } throws: { error in
            guard case .confirmationRequired(let prompt) = error as? CommandError else { return false }
            return prompt.kind == .setEphemeralBaseline && prompt.message.contains(other.name)
        }
        #expect(instance.ephemeralBaselineSnapshot?.id == baseline.id)

        try harness.core.setConfiguration(
            .id(instance.id), assignments: change, consent: Consent([.setEphemeralBaseline]))

        #expect(instance.ephemeralBaselineSnapshot?.id == other.id)
        #expect(harness.machineFiles.restoredSnapshotIDs.isEmpty)
    }
}
