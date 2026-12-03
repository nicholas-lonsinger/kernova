import Foundation
import KernovaAgentCore
import KernovaAgentHost
import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// The state table every reader of a VM's lifecycle answers from, walked as a
/// deterministic simulation: one VM driven through its own operations and
/// session events — bring-ups, a pause and resumes, live captures of a running
/// and of a paused guest, a suspend, a restore, a Force Stop that fails and one
/// another operation holds, and a Restart owed to a session's end — with what
/// each step leaves true written out by the script.
///
/// After every step the agreements those facts fix are checked against what
/// each reader does: the agent hub is frozen exactly while a session's guest
/// is paused, whoever paused it; network recovery is eligible exactly while
/// the guest executes with no stop pending, and reconciles on every edge where
/// that turns true; the once-per-session hook has fired once per session;
/// and what a quit does with the VM is what its operation and session make it.
@MainActor
@Suite("VM lifecycle state table", .caseScoped)
struct VMLifecycleStateTableTests {
    /// What a quit does with the VM, by kind.
    private enum Quit: Equatable {
        case rests, savesTheSession, waitsOut, interrupts
    }

    /// What the guest of the session in memory is doing.
    private enum Guest: Equatable {
        /// The session is a bring-up's, its guest not yet executed.
        case notStarted
        case executing
        case paused
    }

    /// What a step leaves true, as the script states it.
    private struct Expected {
        /// What the guest of the session in memory is doing; `nil` with no
        /// session.
        var guest: Guest?
        var stopPending = false
        var operation: VMOperationKind?
        var owed: [VMFollowUp.Work] = []
        var quit: Quit
        var sessionsStarted: Int
    }

    private struct StopFailed: Error {}

    /// One VM, its agent hub's transport a probe, and each session's attachment
    /// recovery over a scripted network device.
    @MainActor
    private final class Simulation {
        let probe = AgentHubProbe()
        let instance: VMInstance
        /// The device the current session's attachment recovery drives.
        private(set) var device = MockNetworkDeviceControl()
        /// How many times the once-per-session hook has fired.
        private(set) var sessionsStarted = 0
        private var connected = false
        let stateURL = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

        init() {
            instance = VMInstanceFixture.make(guestOS: .macOS, agentConnector: probe)
            instance.activity.onSessionStarted = { [unowned self] in
                sessionsStarted += 1
                return []
            }
        }

        /// Brings a guest up as the engine does — the session bound before its
        /// guest executes, the hub's transport and attachment recovery
        /// installed on it — checking `beforeExecuting` and `afterExecuting`
        /// around the call that has the guest execute.
        @discardableResult
        func bringUp(
            _ kind: VMGuestStartKind = .starting(recovery: false), resolving outcome: VMOutcome = VMOutcome(),
            beforeExecuting: Expected? = nil, afterExecuting: Expected? = nil
        ) throws -> VMOutcome {
            try instance.activity.launchStartGuest(kind, resolving: outcome) { [self] context in
                _ = instance.beginSessionContext(context.bringUp, bootedWithoutAgents: false)
                context.bringUp.bindSessionForTesting(UUID())
                instance.attachAgentTransport(probe)
                device = MockNetworkDeviceControl()
                instance.sessionContext?.networkAttachmentCoordinator = makeRecovery(over: device)
                try await connectOnce()
                if let beforeExecuting { try await check(beforeExecuting, "\(kind), before its guest executes") }
                try await context.bringUp.operation.executingGuest { _ in }
                if let afterExecuting { try await check(afterExecuting, "\(kind), once its guest executes") }
                return .rest(.live, ())
            }
        }

        private func makeRecovery(over device: MockNetworkDeviceControl) -> NetworkAttachmentCoordinator {
            NetworkAttachmentCoordinator(
                vmName: instance.name, device: device, interfaces: MockBridgedInterfaceProvider(),
                linkObserver: MockNetworkLinkObserver(), vmnetNetworks: device.vmnetNetworks,
                entitlements: .unentitled, retryDelays: [], clock: TestEngineClock(),
                isEligible: { [weak instance] in instance?.reconcilesNetworkAttachment ?? false },
                choice: { NetworkChoice(mode: .nat, bridgedInterfaceIdentifier: nil) },
                onAttachmentChange: { _ in })
        }

        /// Opens the one hub connection every freeze the hub broadcasts
        /// reaches: the probe never closes it, so the hub keeps it across
        /// every later attachment.
        private func connectOnce() async throws {
            guard !connected else { return }
            let probe = probe
            try await probe.changed.wait { probe.isStarted }
            #expect(probe.connect())
            connected = true
        }

        /// Whether the hub holds the guest frozen: the last freeze it sent,
        /// once it has handled everything sent to it.
        private func hubFrozen() async throws -> Bool {
            try await probe.settle()
            for command in probe.commands.reversed() {
                if case .setPeerFrozen(let frozen) = command { return frozen }
            }
            return false
        }

        /// The network device's attachment goes, as Virtualization reports it.
        func disconnectNetwork() throws {
            let session = try #require(instance.liveSessionID)
            instance.activity.deliverSessionEvent(.networkAttachmentDisconnected(Disconnected()), from: session)
        }

        private struct Disconnected: Error {}

        func check(
            _ expected: Expected, _ step: String, sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let lifecycle = instance.lifecycle
            let guest: Guest? =
                switch (lifecycle.sessionID, lifecycle.session?.guest) {
                case (nil, _): nil
                case (_, nil): .notStarted
                case (_, .executing?): .executing
                case (_, .paused?): .paused
                }
            #expect(guest == expected.guest, "\(step): guest", sourceLocation: sourceLocation)
            #expect(
                instance.activity.liveSessionIsStopping == expected.stopPending, "\(step): stop",
                sourceLocation: sourceLocation)
            #expect(
                lifecycle.operation?.kind == expected.operation, "\(step): operation", sourceLocation: sourceLocation)
            #expect(lifecycle.owed.map(\.work) == expected.owed, "\(step): owed", sourceLocation: sourceLocation)

            #expect(
                try await hubFrozen() == (expected.guest == .paused), "\(step): hub frozen",
                sourceLocation: sourceLocation)
            #expect(
                instance.reconcilesNetworkAttachment == (expected.guest == .executing && !expected.stopPending),
                "\(step): network recovery eligible", sourceLocation: sourceLocation)
            #expect(
                sessionsStarted == expected.sessionsStarted, "\(step): sessions started",
                sourceLocation: sourceLocation)
            let quit: Quit
            switch lifecycle.quit {
            case .rests: quit = .rests
            case .savesSession(let id):
                quit = .savesTheSession
                #expect(id == lifecycle.session?.id, "\(step): session saved", sourceLocation: sourceLocation)
            case .waitsOut: quit = .waitsOut
            case .interrupts: quit = .interrupts
            }
            #expect(quit == expected.quit, "\(step): quit", sourceLocation: sourceLocation)
        }
    }

    @Test("Every step leaves the facts the script states, and every reader agrees with them")
    func everyReaderAgreesWithTheFacts() async throws {
        let sim = Simulation()
        let instance = sim.instance
        let start = VMOperationKind.bringUp(.guestStart(.starting(recovery: false)))
        let restore = VMOperationKind.bringUp(.guestStart(.restoringSavedState))

        // A cold start: the session exists before its guest executes, and has
        // started once it does.
        try await sim.bringUp(
            beforeExecuting: Expected(guest: .notStarted, operation: start, quit: .interrupts, sessionsStarted: 0),
            afterExecuting: Expected(guest: .executing, operation: start, quit: .interrupts, sessionsStarted: 1)
        ).resolved()
        try await sim.check(Expected(guest: .executing, quit: .savesTheSession, sessionsStarted: 1), "running")
        #expect(sim.device.currentPlan == .nat, "the first execution reconciled")

        // A pause, and a disconnect while the guest cannot take a reconcile.
        try await instance.activity.perform(.pausing) { context in
            try await context.pauseGuest(MockSnapshotSession(guestState: .running))
            return .rest(.live, ())
        }
        try await sim.check(Expected(guest: .paused, quit: .savesTheSession, sessionsStarted: 1), "paused")
        try sim.disconnectNetwork()
        #expect(sim.device.currentPlan == nil)

        // A live capture of the paused guest leaves it paused throughout.
        try await instance.activity.launchedCapture(.live) { capture in
            await VMLiveStateCapture.captureWarm(
                instance, capture, session: MockSnapshotSession(guestState: .paused),
                prepare: {
                    try await sim.check(
                        Expected(
                            guest: .paused, operation: .capturingSnapshot(.live), quit: .waitsOut,
                            sessionsStarted: 1),
                        "a paused guest's capture")
                },
                savingStateTo: { _ in sim.stateURL }, copy: { _ in })
        }
        try await sim.check(Expected(guest: .paused, quit: .savesTheSession, sessionsStarted: 1), "captured paused")

        // The resume reconciles what the pause dropped.
        try await instance.activity.perform(.resuming) { context in
            try await context.resumeGuest(MockSnapshotSession(guestState: .paused))
            return .rest(.live, ())
        }
        try await sim.check(Expected(guest: .executing, quit: .savesTheSession, sessionsStarted: 1), "resumed")
        #expect(sim.device.currentPlan == .nat, "the resume reconciled")

        // A live capture of the running guest pauses it for the write, while a
        // disconnect lands and a sleep pause is owed behind the capture.
        let sessionA = try #require(instance.liveSessionID)
        let sleepPause = VMFollowUp(scope: .session(sessionA), rank: .ordinary, work: .sleepPause) { outcome in
            try instance.activity.launch(.pausing, resolving: outcome) { context in
                try await context.pauseGuest(MockSnapshotSession(guestState: .running))
                return .rest(.live, ())
            }
        }
        try await instance.activity.launchedCapture(.live) { capture in
            await VMLiveStateCapture.captureWarm(
                instance, capture, session: MockSnapshotSession(guestState: .running),
                prepare: {
                    try await sim.check(
                        Expected(
                            guest: .executing, operation: .capturingSnapshot(.live), quit: .waitsOut,
                            sessionsStarted: 1),
                        "a running guest's capture, before its pause")
                },
                savingStateTo: { _ in sim.stateURL },
                copy: { _ in
                    instance.activity.follow(sleepPause)
                    try sim.disconnectNetwork()
                    try await sim.check(
                        Expected(
                            guest: .paused, operation: .capturingSnapshot(.live), owed: [.sleepPause],
                            quit: .waitsOut, sessionsStarted: 1),
                        "a running guest's capture, paused for the write")
                })
        }
        try await sleepPause.outcome.resolved()
        #expect(sim.device.currentPlan == .nat, "the capture's resume reconciled what its pause dropped")
        try await sim.check(
            Expected(guest: .paused, quit: .savesTheSession, sessionsStarted: 1), "paused by the owed sleep pause")

        // A suspend pauses the guest for its write, and its session then ends.
        try await instance.activity.perform(.resuming) { context in
            try await context.resumeGuest(MockSnapshotSession(guestState: .paused))
            return .rest(.live, ())
        }
        try await instance.activity.perform(.saving) { context in
            try await VMLiveStateCapture.suspendState(
                context, session: MockSnapshotSession(guestState: .running), to: context.bundle.saveFileURL)
            try await sim.check(
                Expected(guest: .paused, operation: .saving, quit: .waitsOut, sessionsStarted: 1),
                "a suspend, its guest paused")
            try VMInstanceFixture.writeSaveFile(for: instance)
            context.parkedSession()
            context.endSession()
            return .rest(.atRest(.stopped), ())
        }
        try await sim.check(Expected(quit: .rests, sessionsStarted: 1), "suspended")

        // A restore begins a second session.
        try await sim.bringUp(
            .restoringSavedState,
            beforeExecuting: Expected(guest: .notStarted, operation: restore, quit: .interrupts, sessionsStarted: 1),
            afterExecuting: Expected(guest: .executing, operation: restore, quit: .interrupts, sessionsStarted: 2)
        ).resolved()
        try await sim.check(Expected(guest: .executing, quit: .savesTheSession, sessionsStarted: 2), "restored")

        // A Force Stop that fails leaves the guest running, and recovery
        // reconciles the disconnect that landed while the stop was pending.
        let sessionB = try #require(instance.liveSessionID)
        let failing = try instance.activity.forceStop {}
        try sim.disconnectNetwork()
        try await sim.check(
            Expected(
                guest: .executing, stopPending: true, operation: .forceStopping, quit: .interrupts,
                sessionsStarted: 2),
            "a Force Stop in flight")
        #expect(sim.device.currentPlan == nil)
        instance.activity.deliverSessionEvent(.stopDidFail(StopFailed()), from: sessionB)
        await #expect(throws: StopFailed.self) { try await failing.value() }
        try await sim.check(
            Expected(guest: .executing, quit: .savesTheSession, sessionsStarted: 2), "a Force Stop that failed")
        #expect(sim.device.currentPlan == .nat, "the failed stop's clearing reconciled what its pending stop dropped")

        // A Force Stop a pause holds: the display is shown until the session ends.
        await #expect(throws: VirtualizationError.self) {
            try await instance.activity.perform(.pausing) { context -> VMOperationEnding<Void> in
                let stop = try instance.activity.forceStop {}
                try await sim.check(
                    Expected(
                        guest: .executing, stopPending: true, operation: .pausing, quit: .waitsOut,
                        sessionsStarted: 2),
                    "a Force Stop a pause holds")
                #expect(instance.hasActiveDisplay)
                let sessionID = context.sessionID
                let session = try #require(sessionID)
                instance.activity.deliverSessionEvent(.stopDidComplete, from: session)
                try await stop.resolved()
                try await sim.check(
                    Expected(operation: .pausing, quit: .waitsOut, sessionsStarted: 2),
                    "the pause, its session ended")
                throw VirtualizationError.noVirtualMachine
            }
        }
        try await sim.check(Expected(quit: .rests, sessionsStarted: 2), "force stopped")

        // A Restart owed to a session's end is admitted as that session ends.
        try await sim.bringUp().resolved()
        let sessionC = try #require(instance.liveSessionID)
        let boot = VMFollowUp(
            scope: .afterSession(sessionC), rank: .ordinary, work: .restartBoot, request: .start(recovery: false)
        ) { outcome in
            try sim.bringUp(resolving: outcome)
        }
        try await instance.activity.requestStop(continuingWith: boot) { _ in }
        try await sim.check(
            Expected(guest: .executing, owed: [.restartBoot], quit: .savesTheSession, sessionsStarted: 3),
            "a restart owed")
        #expect(instance.lifecycle.restartPending)
        instance.activity.deliverSessionEvent(.guestDidStop, from: sessionC)
        try await boot.outcome.resolved()
        try await sim.check(Expected(guest: .executing, quit: .savesTheSession, sessionsStarted: 4), "restarted")
        #expect(instance.liveSessionID != sessionC)
    }
}
