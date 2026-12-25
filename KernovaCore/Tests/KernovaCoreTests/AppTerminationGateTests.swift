import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// Covers ``AppTerminationController/handleTerminationRequest()`` — which quits
/// terminate the agent and which downgrade to a GUI close — its save pass,
/// ``AppTerminationController/requestFullQuit()``, and which `terminate:` calls
/// ``AppTerminationController/admitsTerminateCall()`` lets reach AppKit.
///
/// Every controller here asks an ``AppKitFake`` to terminate and reads its quit
/// event and that event's sender from the case.
///
/// The soft quit is exercised against a spy rather than a real
/// ``AppResidencyController``, whose `closeGUIForSoftQuit()` reaches
/// `syncActivationPolicy()` and can terminate.
@Suite("AppTerminationController gate", .serialized, .caseScoped)
@MainActor
struct AppTerminationGateTests {
    private let preferences = makeTestPreferences()

    /// Records the GUI close a downgraded quit asks the residency cluster for.
    @MainActor
    private final class SoftQuitSpy: QuitHosting {
        private(set) var closeCount = 0
        private(set) var calledOffCount = 0

        func closeGUIForSoftQuit() {
            closeCount += 1
        }

        func surfaceCalledOffQuit() {
            calledOffCount += 1
        }
    }

    /// AppKit as the controller sees it: a `terminate:` the controller admits
    /// reaches it, which asks the gate from inside the call unless ``refuses``,
    /// and each answer to a deferred reply is counted.
    @MainActor
    private final class AppKitFake {
        let replied = AsyncGate()
        var refuses = false
        /// The `terminate:` calls that reached AppKit.
        private(set) var terminateCount = 0
        /// Each answer to a deferred reply, in order.
        private(set) var replies: [Bool] = []
        var replyCount: Int { replies.count }
        weak var controller: AppTerminationController?
        /// Whether a `terminate:` is made from inside a `false` reply.
        var terminatesWhenCalledOff = false

        func terminate() {
            guard let controller, controller.admitsTerminateCall() else { return }
            terminateCount += 1
            guard !refuses else { return }
            _ = controller.handleTerminationRequest()
        }

        func reply(_ shouldTerminate: Bool) {
            replies.append(shouldTerminate)
            if !shouldTerminate, terminatesWhenCalledOff { terminate() }
            replied.notify()
        }

        func waitForReply(count: Int = 1) async throws {
            try await replied.wait { replyCount >= count }
        }
    }

    /// A controller over `appKit`, with *Continue running in the menu bar* on,
    /// and whose pending quit was delivered by `quitEvent`.
    private func makeController(
        residency: any QuitHosting = SoftQuitSpy(),
        quitEvent: AppTerminationController.QuitEvent? = nil,
        virtualization: MockVirtualizationService = MockVirtualizationService()
    ) -> (AppTerminationController, VMLibraryViewModel, AppKitFake) {
        let viewModel = makeLibraryViewModel(preferences: preferences, virtualizationService: virtualization)
        viewModel.preferences.keepInMenuBarOnQuit = true
        let appKit = AppKitFake()
        let controller = AppTerminationController(
            viewModel: viewModel, residency: residency,
            pendingQuitEvent: { quitEvent },
            // Every sender is alive and no application: the shape of
            // `osascript`'s quit.
            senderProbe: .init(isProcessAlive: { _ in true }, bundleID: { _ in nil }),
            terminate: { appKit.terminate() },
            replyToTermination: { appKit.reply($0) })
        appKit.controller = controller
        return (controller, viewModel, appKit)
    }

    /// A VM named `name` in `viewModel`'s library, with the library as its
    /// peers.
    private func admitPeer(named name: String, to viewModel: VMLibraryViewModel) -> VMInstance {
        let instance = viewModel.library.admitFixture(name: name)
        instance.peers = viewModel.library
        return instance
    }

    /// Asks for a full quit and answers what it was told.
    private func requestFullQuit(
        _ controller: AppTerminationController
    ) async throws -> AppTerminationController.FullQuitAnswer {
        try await Task { await controller.requestFullQuit() }.joined()
    }

    @Test("A quit AppKit refuses changes nothing, and the next one is a fresh attempt")
    func refusedQuitChangesNothing() async throws {
        let (controller, viewModel, appKit) = makeController()
        let live = admitPeer(named: "Live", to: viewModel)
        live.activity.placeForTesting(.running(sessionID: UUID()))
        let running = live.lifecycle
        let gate = GatedStep()
        let arrival = viewModel.library.beginGatedArrival(named: "Arriving", gate: gate)
        try await gate.waitUntilEntered()
        appKit.refuses = true
        // A ⌘Q, which only closes the GUI.
        #expect(!controller.admitsTerminateCall())
        #expect(!viewModel.library.isTerminating)

        #expect(try await requestFullQuit(controller) == .refused)
        try await drainMainQueue()
        #expect(!viewModel.library.isTerminating)
        #expect(live.lifecycle == running)
        #expect(viewModel.arrivals.map(\.id) == [arrival.id])
        #expect(appKit.replyCount == 0)

        appKit.refuses = false
        #expect(try await requestFullQuit(controller) != .refused)
        try await appKit.waitForReply()
        #expect(live.lifecycle == .suspended)
        #expect(appKit.replyCount == 1)

        gate.release()
        try await arrival.settle()
    }

    @Test("A second full quit joins the pass already running rather than starting another")
    func secondFullQuitJoinsTheFirst() async throws {
        let (controller, viewModel, appKit) = makeController()
        let stuck = admitPeer(named: "Stuck", to: viewModel)
        stuck.activity.placeForTesting(.running(sessionID: UUID()))
        let gate = GatedStep()
        let save = try stuck.activity.launch(.saving) { _ in
            try await gate.pass()
            return .rest(.asStarted, ())
        }
        try await gate.waitUntilEntered()

        #expect(try await requestFullQuit(controller) != .refused)
        #expect(try await requestFullQuit(controller) != .refused)
        #expect(appKit.terminateCount == 1)

        gate.release()
        try await save.resolved()
        try await appKit.waitForReply()
        try await drainMainQueue()
        #expect(appKit.replyCount == 1)
    }

    @Test("A quit AppKit begins while the pass runs is deferred to it, not downgraded")
    func quitDuringThePassIsDeferred() async throws {
        let softQuit = SoftQuitSpy()
        let (controller, viewModel, appKit) = makeController(residency: softQuit)
        let stuck = admitPeer(named: "Stuck", to: viewModel)
        stuck.activity.placeForTesting(.running(sessionID: UUID()))
        let gate = GatedStep()
        let save = try stuck.activity.launch(.saving) { _ in
            try await gate.pass()
            return .rest(.asStarted, ())
        }
        try await gate.waitUntilEntered()

        #expect(try await requestFullQuit(controller) != .refused)
        // A ⌘Q, a logout, or a TCC revocation landing during the pass:
        // deferred rather than vetoed, because a `.cancel` reaches loginwindow
        // as a refusal to shut down.
        #expect(controller.handleTerminationRequest() == .later)
        #expect(!controller.admitsTerminateCall())

        gate.release()
        try await save.resolved()
        try await appKit.waitForReply()
        try await drainMainQueue()
        #expect(softQuit.closeCount == 0)
        #expect(appKit.replyCount == 1)
        // The call AppKit makes to finish a quit Apple Event's termination.
        #expect(controller.admitsTerminateCall())
    }

    @Test("A save that fails calls the quit off, and the next quit saves every VM")
    func failedSaveCallsTheQuitOff() async throws {
        let virtualization = MockVirtualizationService()
        let session = MockSnapshotSession(guestState: .running)
        await session.setSaveError(VirtualizationError.noVirtualMachine)
        virtualization.saveSession = session
        let residency = SoftQuitSpy()
        let (controller, viewModel, appKit) = makeController(
            residency: residency, virtualization: virtualization)
        let presenter = MockVMLibraryPresenting()
        viewModel.presenter = presenter
        let failing = admitPeer(named: "Failing", to: viewModel)
        let failingSession = UUID()
        failing.activity.placeForTesting(.running(sessionID: failingSession))
        let other = admitPeer(named: "Other", to: viewModel)
        let otherSession = UUID()
        other.activity.placeForTesting(.running(sessionID: otherSession))
        let gate = GatedStep()
        let arrival = viewModel.library.beginGatedArrival(named: "Arriving", gate: gate)
        try await gate.waitUntilEntered()

        #expect(try await requestFullQuit(controller) != .refused)
        try await appKit.waitForReply()
        try await drainMainQueue()
        #expect(appKit.replies == [false])
        #expect(failing.liveSessionID == failingSession)
        #expect(failing.lifecycle.guestIsExecuting)
        #expect(other.liveSessionID == otherSession)
        #expect(other.lifecycle.guestIsExecuting)
        #expect(virtualization.saveCallCount == 1)
        #expect(virtualization.forceStopCallCount == 0)
        #expect(viewModel.arrivals.map(\.id) == [arrival.id])
        #expect(!viewModel.library.isTerminating)
        #expect(presenter.errorTitles == ["Couldn\u{2019}t Quit Kernova"])
        #expect(presenter.errors.first?.contains("\u{201C}Failing\u{201D}") == true)
        #expect(residency.calledOffCount == 1)
        try #require(appKit.replies == [false])

        virtualization.saveSession = nil
        try await waitForChange { viewModel.library.termination == .notBegun }
        #expect(try await requestFullQuit(controller) != .refused)
        try await appKit.waitForReply(count: 2)
        #expect(appKit.replies == [false, true])
        #expect(failing.status == .suspended)
        #expect(other.status == .suspended)

        gate.release()
        try await arrival.settle()
    }

    @Test("A terminate: made while the quit is being called off never reaches AppKit")
    func terminateDuringTheCallOffIsTurnedBack() async throws {
        let virtualization = MockVirtualizationService()
        let session = MockSnapshotSession(guestState: .running)
        await session.setSaveError(VirtualizationError.noVirtualMachine)
        virtualization.saveSession = session
        let (controller, viewModel, appKit) = makeController(virtualization: virtualization)
        appKit.terminatesWhenCalledOff = true
        let failing = admitPeer(named: "Failing", to: viewModel)
        failing.activity.placeForTesting(.running(sessionID: UUID()))

        #expect(try await requestFullQuit(controller) != .refused)
        try await appKit.waitForReply()
        try await drainMainQueue()
        #expect(appKit.terminateCount == 1)
    }

    // MARK: - What a Quit Waits Out

    @Test("A quit waits out a snapshot trash")
    func quitWaitsOutASnapshotTrash() async throws {
        let (controller, viewModel, appKit) = makeController()
        let instance = admitPeer(named: "Trashing", to: viewModel)
        instance.activity.placeForTesting(.stopped)
        let gate = GatedStep()
        let trash = try instance.activity.launch(.deletingSnapshot) { _ in
            try await gate.pass()
            return .rest(.asStarted, ())
        }
        try await gate.waitUntilEntered()

        #expect(try await requestFullQuit(controller) != .refused)
        try await drainMainQueue()
        #expect(viewModel.library.isTerminating)
        #expect(appKit.replyCount == 0)

        gate.release()
        try await trash.resolved()
        try await appKit.waitForReply()
        #expect(appKit.replyCount == 1)
    }

    @Test("A quit saves every other live VM while one VM's save is still running")
    func quitSavesOtherVMsBeforeWaiting() async throws {
        let (controller, viewModel, appKit) = makeController()
        let stuck = admitPeer(named: "Stuck", to: viewModel)
        stuck.activity.placeForTesting(.running(sessionID: UUID()))
        let gate = GatedStep()
        let save = try stuck.activity.launch(.saving) { _ in
            try await gate.pass()
            return .rest(.asStarted, ())
        }
        try await gate.waitUntilEntered()
        let live = admitPeer(named: "Live", to: viewModel)
        live.activity.placeForTesting(.running(sessionID: UUID()))

        #expect(try await requestFullQuit(controller) != .refused)
        try await waitForChange { live.lifecycle == .suspended }
        #expect(stuck.lifecycle.operation?.kind == .saving)
        #expect(appKit.replyCount == 0)

        gate.release()
        try await save.resolved()
        try await appKit.waitForReply()
        #expect(stuck.lifecycle == .suspended)
    }

    @Test("A quit a script sent terminates and saves, whichever handler delivered it")
    func scriptedQuitTerminates() async throws {
        let softQuit = SoftQuitSpy()
        let (controller, _, appKit) = makeController(residency: softQuit, quitEvent: .init(senderPID: 1))

        #expect(controller.handleTerminationRequest() == .later)

        try await appKit.waitForReply()
        #expect(softQuit.closeCount == 0)
    }
}
