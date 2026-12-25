import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// Covers ``AppTerminationController`` — which quits terminate the agent and
/// which downgrade to a GUI close, when it asks AppKit to terminate, the gate,
/// and its save pass.
///
/// Every controller here asks an ``AppKitFake`` to terminate and reads its quit
/// event from the case. Asking the gate directly stands for a quit Apple Event.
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
        var isWindowlessAndSetToQuit = false

        func closeGUIForSoftQuit() {
            closeCount += 1
        }

        func surfaceCalledOffQuit() {
            calledOffCount += 1
        }
    }

    /// AppKit as the controller sees it: `terminate:` asks the gate from inside
    /// the call unless ``refuses``, waits out a deferred reply in a run loop of
    /// its own mode, and ends the process unasked when called during that wait.
    @MainActor
    private final class AppKitFake {
        let replied = AsyncGate()
        var refuses = false
        /// The `terminate:` calls made of AppKit.
        private(set) var terminateCount = 0
        /// Each answer to a deferred reply, in order.
        private(set) var replies: [Bool] = []
        var replyCount: Int { replies.count }
        /// Whether a `terminate:` made during a wait ended the process.
        private(set) var endedUnasked = false
        weak var controller: AppTerminationController?
        /// Run from inside a `false` reply.
        var whenCalledOff: (() -> Void)?

        private var isWaiting = false
        private var isAnswered = false

        /// The mode of the deferred reply's wait: one of the common modes, as
        /// AppKit's is, and not the default one.
        private static let waitMode: RunLoop.Mode = {
            let mode = RunLoop.Mode("app.kernova.test.terminate-wait")
            CFRunLoopAddCommonMode(CFRunLoopGetMain(), CFRunLoopMode(mode.rawValue as CFString))
            return mode
        }()

        func terminate() {
            terminateCount += 1
            guard !isWaiting else {
                endedUnasked = true
                replied.notify()
                return
            }
            guard !refuses, let controller else { return }
            isAnswered = false
            guard controller.handleTerminationRequest() == .later else { return }
            waitForTheReplyInItsOwnMode()
        }

        private func waitForTheReplyInItsOwnMode() {
            isWaiting = true
            defer { isWaiting = false }
            let abandoned = Date(timeIntervalSinceNow: testWaitBackstop)
            while !isAnswered, controller != nil, Date() < abandoned {
                runOnePass()
            }
            // Blocks queued in the turn of the reply run inside the wait too.
            runOnePass()
        }

        private func runOnePass() {
            _ = RunLoop.main.run(mode: Self.waitMode, before: Date(timeIntervalSinceNow: 0.05))
        }

        func reply(_ shouldTerminate: Bool) {
            replies.append(shouldTerminate)
            isAnswered = true
            if !shouldTerminate { whenCalledOff?() }
            replied.notify()
        }

        /// Waits for `count` answers, or for the process to have ended unasked.
        func waitForReply(count: Int = 1) async throws {
            try await replied.wait { replyCount >= count || endedUnasked }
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

    /// Asks for a full quit and waits for it to be taken.
    private func fullQuit(_ controller: AppTerminationController) async throws {
        _ = try await Task { try await controller.fullQuit() }.joined()
    }

    /// Waits until the run loop has run, in its default mode, every block queued
    /// there before this call.
    private func drainDefaultMode() async throws {
        try await Backstop("drainDefaultMode()").park { resume in
            RunLoop.main.perform(inModes: [.default]) { resume(()) }
        }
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
        controller.quit(.quitCommand)
        try await drainDefaultMode()
        #expect(appKit.terminateCount == 0)
        #expect(!viewModel.library.isTerminating)

        await #expect(throws: CommandError.quitRefused) { try await fullQuit(controller) }
        try await drainMainQueue()
        #expect(!viewModel.library.isTerminating)
        #expect(live.lifecycle == running)
        #expect(viewModel.arrivals.map(\.id) == [arrival.id])
        #expect(appKit.replyCount == 0)

        appKit.refuses = false
        try await fullQuit(controller)
        try await appKit.waitForReply()
        #expect(live.lifecycle == .suspended)
        #expect(appKit.replyCount == 1)

        gate.release()
        try await arrival.settle()
    }

    @Test("While the pass runs, every further quit is part of it and AppKit is asked once")
    func quitsDuringThePassArePartOfIt() async throws {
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

        try await fullQuit(controller)
        for request in QuitRequest.allCases { controller.quit(request) }
        try await fullQuit(controller)
        // A logout or a TCC revocation landing during the pass: deferred
        // rather than vetoed, because a `.cancel` reaches loginwindow as a
        // refusal to shut down.
        #expect(controller.handleTerminationRequest() == .later)

        gate.release()
        try await save.resolved()
        try await appKit.waitForReply()
        try await drainDefaultMode()
        #expect(appKit.terminateCount == 1)
        #expect(!appKit.endedUnasked)
        #expect(softQuit.closeCount == 0)
        #expect(appKit.replies == [true])
        #expect(controller.isLeaving)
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

        try await fullQuit(controller)
        try await appKit.waitForReply()
        try await drainMainQueue()
        #expect(appKit.replies == [false])
        #expect(residency.closeCount == 0)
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
        try await fullQuit(controller)
        try await appKit.waitForReply(count: 2)
        #expect(appKit.replies == [false, true])
        #expect(failing.status == .suspended)
        #expect(other.status == .suspended)

        gate.release()
        try await arrival.settle()
    }

    @Test("A quit asked for while one is being called off is asked of AppKit after its wait")
    func quitDuringTheCallOffWaitsForAppKit() async throws {
        let virtualization = MockVirtualizationService()
        let session = MockSnapshotSession(guestState: .running)
        await session.setSaveError(VirtualizationError.noVirtualMachine)
        virtualization.saveSession = session
        let (controller, viewModel, appKit) = makeController(virtualization: virtualization)
        appKit.whenCalledOff = {
            virtualization.saveSession = nil
            controller.quit(.fullQuit)
        }
        let failing = admitPeer(named: "Failing", to: viewModel)
        failing.activity.placeForTesting(.running(sessionID: UUID()))
        let other = admitPeer(named: "Other", to: viewModel)
        other.activity.placeForTesting(.running(sessionID: UUID()))

        try await fullQuit(controller)
        try await appKit.waitForReply(count: 2)
        #expect(!appKit.endedUnasked)
        #expect(appKit.terminateCount == 2)
        #expect(appKit.replies == [false, true])
        #expect(failing.status == .suspended)
        #expect(other.status == .suspended)
    }

    // MARK: - The Last Window Closing

    @Test("A full quit asked for behind the last window closing outlives that state")
    func fullQuitStrengthensTheLastWindowsAsk() async throws {
        let residency = SoftQuitSpy()
        let (controller, _, appKit) = makeController(residency: residency)
        residency.isWindowlessAndSetToQuit = true

        controller.quit(.lastWindowClosed)
        // Started in this turn, ahead of the block that asks AppKit.
        let quit = Task.immediate { try await controller.fullQuit() }
        residency.isWindowlessAndSetToQuit = false
        _ = try await quit.joined()

        try await appKit.waitForReply()
        #expect(appKit.terminateCount == 1)
        #expect(appKit.replies == [true])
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

        try await fullQuit(controller)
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

        try await fullQuit(controller)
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
