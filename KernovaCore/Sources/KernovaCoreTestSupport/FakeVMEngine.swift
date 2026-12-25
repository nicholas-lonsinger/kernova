import Foundation
import KernovaCommandModel

#if SWIFT_PACKAGE
import KernovaTestSupport
#endif

@testable import KernovaCore

/// The ``VMEngine`` tests run the real ``VirtualizationService`` on: every
/// machine it makes is a ``FakeVMSession``, which answers by this engine's
/// script and counts into it.
///
/// A VM a fixture places live holds one of these sessions too
/// (``VMInstance/place(_:)``), so a test scripts and counts a placed VM's
/// guest and a started one's alike.
@MainActor
final class FakeVMEngine: VMEngine {
    // MARK: - Call Tracking

    /// How many machines bring-ups asked for: one for each start, and one for
    /// a revert's resume.
    private(set) var startCallCount = 0
    /// The sessions made, in order.
    private(set) var sessions: [FakeVMSession] = []
    /// The configuration the last machine was made from.
    private(set) var configurationAtStart: VMConfiguration?
    /// How the last guest to begin executing was brought up.
    private(set) var lastStartRoute: GuestStartRoute?

    private(set) var stopCallCount = 0
    /// Fires as each shutdown request arrives, after ``stopCallCount`` rises
    /// — the moment a stop or restart starts waiting on the power-off, which
    /// changes no state a test can observe.
    let stopRequested = AsyncGate()
    private(set) var forceStopCallCount = 0
    /// Fires as each stop is sent, after ``forceStopCallCount`` rises.
    let forceStopSent = AsyncGate()
    private(set) var pauseCallCount = 0
    /// How many paused guests were handed back; a restored session's first
    /// resume is a start.
    private(set) var resumeCallCount = 0
    /// How many guests had their state written, by a suspend or a capture.
    private(set) var saveCallCount = 0

    // MARK: - Script

    /// Whether the guest ignores the ACPI shutdown a stop request sends, as a
    /// macOS guest resting at its login screen does: the request is delivered
    /// and the VM keeps running.
    var guestIgnoresShutdownRequest = false
    /// Parks a shutdown request once it has arrived and before it is
    /// delivered, so a test can act while the request is still being sent.
    var stopRequestGate: GatedStep?
    /// Whether a sent stop completes; off, it stays in flight — as when the
    /// VM process doesn't answer — until a test delivers its end.
    var forceStopCompletes = true
    /// What a sent stop fails with, the guest running on, standing in for a
    /// VM Virtualization cannot stop.
    var forceStopError: (any Error)?

    /// Parks a bring-up as it asks for its machine, before any session is
    /// bound.
    var makeSessionGate: GatedStep?
    /// Thrown in place of a machine, standing in for a configuration the
    /// engine refuses to build.
    var makeSessionError: (any Error)?
    /// Thrown by the call a guest first executes in: a boot's start, or a
    /// restored session's resume.
    var startError: (any Error)?
    /// Thrown by the load of a saved state.
    var restoreError: (any Error)?
    /// Parks the call a guest first executes in, once its session is bound
    /// and before the guest is up.
    var startGate: GatedStep?
    /// Runs as a guest begins executing — where a test reads what the
    /// bring-up committed before the guest could write anything.
    var whenGuestExecutes: (@MainActor () -> Void)?
    /// Thrown by every write of a guest's state once its file is written,
    /// whichever VM's — where a test must set or clear it without suspending.
    var saveError: (any Error)?
    /// Parks a pause before the guest is paused.
    var pauseGate: GatedStep?

    /// The vmnet service the sessions' network views come from, which no
    /// machine made here joins.
    private let vmnetNetworks = VmnetNetworkService.scripted()

    // MARK: - VMEngine

    func makeSession(
        from configuration: VMConfiguration, bundleURL: URL, events: VMSessionEvents
    ) async throws -> VMEngineSession {
        startCallCount += 1
        configurationAtStart = configuration
        try await makeSessionGate?.pass()
        if let makeSessionError { throw makeSessionError }
        let session = FakeVMSession(
            guestState: .notStarted, writesStateFile: true, engine: self, events: events)
        sessions.append(session)
        return VMEngineSession(
            session: session,
            products: VMSessionBuildProducts(
                serialInputPipe: Pipe(), serialOutputPipe: Pipe(), coldRemovableMedia: [],
                directoryShare: nil, vmnetNetworks: vmnetNetworks.sessionNetworks(ownedBy: configuration.id)),
            network: nil)
    }

    /// A session identified `id` whose guest is found `guestState`, delivering
    /// into `events` — what a VM placed live holds.
    func placedSession(id: UUID, guestState: FakeVMSession.GuestState, events: VMSessionEvents) -> FakeVMSession {
        FakeVMSession(id: id, guestState: guestState, writesStateFile: true, engine: self, events: events)
    }

    // MARK: - What Sessions Report

    func guestStarting(_ route: GuestStartRoute) async throws {
        if let startError { throw startError }
        lastStartRoute = route
        whenGuestExecutes?()
        try await startGate?.pass()
    }

    func stateRestoring() throws {
        if let restoreError { throw restoreError }
    }

    /// Delivers the ACPI request; a guest that honors it powers off, which
    /// reaches the VM as the session event the real guest raises.
    func stopRequested(of sessionID: UUID, _ events: VMSessionEvents?) async throws {
        stopCallCount += 1
        stopRequested.notify()
        try await stopRequestGate?.pass()
        guard !guestIgnoresShutdownRequest else { return }
        events?.handle(sessionID, .guestDidStop)
    }

    /// Unless ``forceStopCompletes`` is off, the stop completes or fails with
    /// ``forceStopError``, as the session event the real stop's completion
    /// raises.
    func stopSent(to sessionID: UUID, _ events: VMSessionEvents?) {
        forceStopCallCount += 1
        forceStopSent.notify()
        guard forceStopCompletes else { return }
        events?.handle(sessionID, forceStopError.map { .stopDidFail($0) } ?? .stopDidComplete)
    }

    func guestPausing() async throws {
        pauseCallCount += 1
        try await pauseGate?.pass()
    }

    func guestResumed() {
        resumeCallCount += 1
    }

    func stateSaved() {
        saveCallCount += 1
    }
}

extension VirtualizationService {
    /// The real service over `engine`, on a Mac whose protected data is
    /// readable.
    static func testing(on engine: FakeVMEngine = FakeVMEngine()) -> VirtualizationService {
        VirtualizationService(engine: engine, guestAgents: .testing, isProtectedDataAvailable: { true })
    }
}

extension VMInstance {
    /// The engine the library holding this VM runs on, or `nil` for a VM no
    /// library holds.
    private var libraryEngine: FakeVMEngine? {
        (peers as? VMLibrary)?.lifecycle.virtualizationService.engine as? FakeVMEngine
    }

    /// Places this VM at `lifecycle` (``VMActivity/placeForTesting(_:)``), a
    /// placement holding a session given the session a bring-up would have
    /// bound: one of `engine`'s — its library's engine unless a test names
    /// another, and an engine of its own for a VM no library holds.
    func place(_ lifecycle: VMLifecycle, on engine: FakeVMEngine? = nil) {
        activity.placeForTesting(lifecycle)
        holdPlacedSession(on: engine)
    }

    /// Gives a VM already placed holding a session the session a bring-up
    /// would have bound, as ``place(_:on:)`` does. A VM placed again on the
    /// session it holds keeps that session's context.
    func holdPlacedSession(on engine: FakeVMEngine? = nil) {
        guard let sessionID = lifecycle.sessionID else { return }
        let held = sessionContext.flatMap { $0.session?.id == sessionID ? $0 : nil }
        let context = held ?? beginSessionContextForTesting()
        context.session = (engine ?? libraryEngine ?? FakeVMEngine()).placedSession(
            id: sessionID, guestState: lifecycle.guestIsPaused ? .paused : .running,
            events: makeSessionEvents())
    }

    /// This VM, holding its placed session (``holdPlacedSession(on:)``).
    func holdingPlacedSession(on engine: FakeVMEngine) -> VMInstance {
        holdPlacedSession(on: engine)
        return self
    }

    /// The fake session this VM holds; a test that reads it holds a VM
    /// brought up or placed on a ``FakeVMEngine``.
    var fakeSession: FakeVMSession {
        guard let session = session as? FakeVMSession else {
            preconditionFailure("'\(name)' holds no fake session: \(String(describing: session))")
        }
        return session
    }
}
