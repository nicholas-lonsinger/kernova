import Foundation
import KernovaCommandModel

/// A VM's lifecycle — the one value ``VMActivity`` stores, which every reader
/// of the VM's state reads and admission decides over: where the VM is and
/// what holds it (``state``), the work Kernova owes it (``owed``), and the
/// failure its last attempt left (``failure``).
///
/// Every fact is an accessor here — the session, whether its guest runs, the
/// stop pending on it, the operation — answered the same way whichever state
/// holds it.
///
/// A VM's state is read as one of three things, each with one home: what is
/// true now — a fact here; whether something may happen now — admission
/// (``VMAdmission``, ``VMCapabilityCatalog``); and what to show — the
/// projection in `VMLifecycle+Display.swift`.
package struct VMLifecycle: Sendable {
    /// Where a VM rests with nothing live — what its bundle says, whatever
    /// failed on the way there (``VMLifecycle/failure``).
    package enum Rest: Sendable, Equatable {
        /// Powered off, with no saved state to come back on.
        case stopped
        /// In the library but never booted — Start runs the guest setup first.
        case initialBoot
        /// Suspended to disk: the guest's memory is in the bundle's suspend
        /// slot.
        case suspended

        /// Where a VM with nothing live rests as its bundle stands: never
        /// booted while a guest setup — either guest's — survives, which
        /// outranks a suspend slot, and otherwise suspended while the slot is
        /// on disk.
        nonisolated static func derived(for configuration: VMConfiguration, layout: VMBundleLayout) -> Rest {
            if configuration.pendingGuestSetup != nil { return .initialBoot }
            return layout.hasSaveFile ? .suspended : .stopped
        }
    }

    /// A session whose guest has executed: a `VZVirtualMachine` in memory
    /// that has run.
    package struct Session: Sendable, Equatable {
        /// What a session's guest is doing, as the platform reported it to
        /// the calls Kernova awaited.
        package enum Guest: Sendable, Equatable {
            case executing
            /// Paused with its memory still live — whoever paused it.
            case paused
        }

        package let id: UUID
        /// Written only by the calls that carry the token of the platform call
        /// that changed it (``guestExecuted(_:in:)``, ``guestPaused(_:in:)``).
        package fileprivate(set) var guest: Guest
        /// Whether a graceful shutdown request to the session's guest is being
        /// sent (``VMActivity/requestStop(_:)``).
        package fileprivate(set) var stopRequestInFlight = false

        /// The session `id` names, whose guest the call `execution` was minted
        /// for has just had execute for the first time.
        fileprivate init(firstExecutionOf id: UUID, _ execution: borrowing VMGuestExecution) {
            self.id = id
            self.guest = .executing
        }
    }

    /// Where a VM is with nothing holding it.
    enum Place: Sendable, Equatable {
        case rests(Rest)
        case live(Session)
    }

    /// What the operation holding a VM stands on.
    enum Footing: Sendable, Equatable {
        /// Nothing in memory: the rest the VM was admitted at.
        case rests(Rest)
        /// A bring-up's session whose guest no call has reported executing,
        /// over the rest the VM stood at when it was bound, and the
        /// operation's own stop while one is in flight on it. It becomes the
        /// live session once the call that has its guest execute returns
        /// (``guestExecuted(_:in:)``) — never, for the macOS installer's run,
        /// whose call returns only once the install has ended.
        case unstarted(UUID, over: Rest, stop: VMOutcome?)
        /// The operation's session ended mid-operation, and how.
        case ended(VMSessionEnd)
        /// A session whose guest has executed, and the stop sent to it while
        /// one is in flight.
        case live(Session, stop: VMSessionStop?)
    }

    /// Where a VM is and what holds it.
    enum State: Sendable, Equatable {
        /// Nothing holds the VM.
        case settled(Place)
        /// An operation with a body of its own holds the VM, standing on what
        /// its ``Footing`` says.
        case operating(VMOperation, on: Footing)
        /// A Force Stop holds the VM, terminating a session no other operation
        /// holds, and resolves `outcome` when it ends
        /// (``VMOperationKind/forceStopping``).
        case forceStopping(Session, VMOutcome)
        /// Evicted from the library; admits nothing.
        case removed
    }

    /// Where a VM stands, whatever holds it — what a surface shows of a VM no
    /// operation's own status covers.
    package enum Standing: Sendable, Equatable {
        /// Nothing is live: the rest the VM is settled at, or — while an
        /// operation holds it — the rest it was admitted at, or the one its
        /// session's end left.
        case rests(Rest)
        /// A session whose guest has executed.
        case live(Session)
        case removed
    }

    /// A VM's standing with the session's identity set aside — what a settled
    /// request is decided against, and what an operation records it was
    /// admitted from.
    package enum Settled: Sendable, Equatable {
        case rests(Rest)
        case live(Session.Guest)
        case removed

        /// Whether the VM rests with nothing live.
        var isAtRest: Bool {
            guard case .rests = self else { return false }
            return true
        }

        /// Whether a session whose guest has executed is live.
        var isLive: Bool {
            guard case .live = self else { return false }
            return true
        }
    }

    var state: State
    /// What Kernova owes the VM: the follow-ups the VM is free for —
    /// restorations first, each rank in arrival order — and, among them in
    /// arrival order, the boots owed to a session's end
    /// (``VMFollowUp/Scope/afterSession(_:)``), which the drain passes over.
    ///
    /// An admission resolving the outcome of a boot owed to a session that has
    /// ended is that boot's own, and the only one that carries the session's
    /// changes forward.
    var owed: [VMFollowUp] = []

    /// What the VM's last attempt left: the Start, Resume or Suspend that ran
    /// and failed, or the error Virtualization stopped its last session with
    /// — wherever the VM has rested since. Written in the step that commits
    /// where the failure left the VM, and cleared as the next start, resume,
    /// suspend or revert admitted as new work is committed
    /// (``begin(_:origin:outcome:restoresEphemeralBaseline:sessionChanges:)``,
    /// ``VMOperationKind/supersedesFailure``): not by the Ephemeral baseline
    /// revert that settles the session's end, nor by a quit's save.
    var failure: VMFailure?

    /// A VM resting at `rest`, holding nothing and owed nothing.
    init(rest: Rest) {
        state = .settled(.rests(rest))
    }

    // MARK: - Facts

    /// The session whose guest has executed, whatever holds it.
    package var session: Session? {
        switch state {
        case .settled(.live(let session)), .operating(_, .live(let session, _)), .forceStopping(let session, _):
            session
        case .settled(.rests), .operating, .removed:
            nil
        }
    }

    /// The identity of the session in memory — one whose guest has executed,
    /// or a bring-up's before it has — the token every asynchronous hand-off
    /// and delivered event carries, so one raised against a released session
    /// is dropped. A `VZVirtualMachine` is in memory exactly while this is
    /// non-`nil`.
    package var sessionID: UUID? {
        if let session { return session.id }
        guard case .operating(_, .unstarted(let id, _, _)) = state else { return nil }
        return id
    }

    /// The operation holding the VM — one with a body, or the Force Stop
    /// terminating a session nothing else holds — or `nil` while nothing
    /// does.
    package var operation: VMOperation? {
        switch state {
        case .operating(let operation, _): operation
        case .forceStopping(let session, let outcome): VMOperation(forceStopping: session, outcome: outcome)
        case .settled, .removed: nil
        }
    }

    /// The stop sent to the session while one is in flight — only ever on a
    /// session an operation holds, and a Force Stop only on one whose guest
    /// has executed.
    var pendingStop: VMSessionStop? {
        switch state {
        case .operating(_, .live(_, let stop)): stop
        case .operating(_, .unstarted(_, _, let stop?)): .byOperation(stop)
        case .forceStopping(_, let outcome): .forceStop(outcome)
        case .settled, .operating, .removed: nil
        }
    }

    /// The outcome of the Force Stop terminating the session, while one is in
    /// flight; admission refuses new work on the session meanwhile.
    var pendingForceStop: VMOutcome? { pendingStop?.forceStopOutcome }

    /// How the operation's session ended, once it has.
    var sessionEnd: VMSessionEnd? {
        guard case .operating(_, .ended(let end)) = state else { return nil }
        return end
    }

    /// Whether the session's guest is executing.
    package var guestIsExecuting: Bool { session?.guest == .executing }

    /// Whether the session's guest is paused after having executed, whoever
    /// paused it: its agents run nothing, and Virtualization refuses it a
    /// shutdown request.
    package var guestIsPaused: Bool { session?.guest == .paused }

    /// Whether the guest executes with no stop pending on its session — what
    /// a network reconcile, a drop, a guest drag and the clipboard each need
    /// of it.
    package var guestRuns: Bool { guestIsExecuting && pendingStop == nil }

    /// Whether nothing holds the VM — at rest, live, or removed.
    var isSettled: Bool { operation == nil }

    /// Whether nothing holds the VM and nothing is live in it — what a
    /// bring-up begins from.
    package var isAtRest: Bool {
        guard case .settled(.rests) = state else { return false }
        return true
    }

    /// Whether the VM has been evicted from the library.
    var isRemoved: Bool { state == .removed }

    /// Where the VM stands, whatever holds it.
    package var standing: Standing {
        switch state {
        case .settled(.rests(let rest)), .operating(_, .rests(let rest)), .operating(_, .unstarted(_, let rest, _)):
            .rests(rest)
        case .operating(_, .ended):
            .rests(.stopped)
        case .settled(.live(let session)), .operating(_, .live(let session, _)), .forceStopping(let session, _):
            .live(session)
        case .removed:
            .removed
        }
    }

    /// Where the VM stands with the session's identity set aside.
    var standingSettled: Settled {
        switch standing {
        case .rests(let rest): .rests(rest)
        case .live(let session): .live(session.guest)
        case .removed: .removed
        }
    }

    /// Where the VM stands while nothing holds it, `nil` while an operation
    /// does.
    package var settled: Settled? { operation == nil ? standingSettled : nil }

    /// The kind whose declaration answers for the operation holding the VM —
    /// what admission decides against and the display presents: its own, or
    /// ``VMOperationKind/forceStopping`` while a Force Stop is terminating its
    /// session. `nil` while nothing holds the VM.
    ///
    /// Not what a quit reads (``quit``): that is the operation's own body,
    /// whatever its session is doing.
    var holder: VMOperationKind? {
        guard let operation else { return nil }
        return pendingForceStop == nil ? operation.kind : .forceStopping
    }

    /// Whether the VM counts as holding its machine identity and MAC address
    /// against another VM's bring-up and a live network-mode switch.
    var holdsLiveIdentity: Bool {
        guard let holder else { return session != nil }
        switch holder.declaration.holdsIdentity {
        case .always: return true
        case .viaSession: return sessionID != nil
        case .never: return false
        }
    }

    /// Where the VM would settle were the operation holding it to end as it
    /// started — what a request during the operation is classified against:
    /// where the VM rests once its session has ended, or once the Force Stop
    /// in flight on it lands, and where the operation was admitted from
    /// otherwise; where it stands while nothing holds it.
    func settledBasis(slotOnDisk: Bool) -> Settled {
        guard let operation else { return standingSettled }
        if sessionEnd != nil || pendingForceStop != nil {
            return .rests(VMRestWithoutSlot.stopped.rest(slotOnDisk: slotOnDisk))
        }
        return operation.admittedFrom
    }

    /// Whether a restart is owed to the live session's end: a Restart,
    /// Restart Anyway or Force Restart admitted on it that nothing has
    /// withdrawn.
    package var restartPending: Bool {
        guard let id = sessionID else { return false }
        return owed.contains { $0.scope == .afterSession(id) }
    }

    // MARK: - Quit

    /// What a quit does with a VM.
    package enum QuitStanding: Sendable, Equatable {
        /// Nothing: nothing is live and nothing holds it.
        case rests
        /// Save-suspends the live session nothing holds.
        case savesSession(UUID)
        /// Waits for the operation holding it to end.
        case waitsOut
        /// Ends the operation holding it where it stands.
        case interrupts
    }

    /// What a quit does with this VM — the one answer the termination's gate,
    /// its save pass and the residency check each read.
    ///
    /// An operation answers by its own kind's declaration: a quit waits on or
    /// interrupts the operation's body, whatever its session is doing.
    package var quit: QuitStanding {
        if let operation {
            switch operation.kind.declaration.quit {
            case .waitOut: return .waitsOut
            case .interrupt: return .interrupts
            // Synchronous: no quit lands while it holds the VM.
            case .notApplicable: return .rests
            }
        }
        return session.map { .savesSession($0.id) } ?? .rests
    }

    // MARK: - Transitions

    /// Removes the VM, which ends whatever held it.
    mutating func remove() {
        state = .removed
    }

    /// Commits an operation of `kind`, admitted for `origin`, on the VM where
    /// it is settled, which resolves `outcome` when it ends — clearing the
    /// failure it supersedes as new work. Changes nothing on a VM something
    /// holds or that is removed, where admission commits no operation.
    mutating func begin(
        _ kind: VMBodyKind, origin: VMRequestOrigin, outcome: VMOutcome, restoresEphemeralBaseline: Bool = false,
        sessionChanges: VMSessionChanges = .untouched
    ) {
        let admittedFrom: Settled
        let footing: Footing
        switch state {
        case .settled(.rests(let rest)):
            (admittedFrom, footing) = (.rests(rest), .rests(rest))
        case .settled(.live(let session)):
            (admittedFrom, footing) = (.live(session.guest), .live(session, stop: nil))
        case .operating, .forceStopping, .removed:
            return
        }
        state = .operating(
            VMOperation(
                kind: kind.operationKind, admittedFrom: admittedFrom, outcome: outcome,
                restoresEphemeralBaseline: restoresEphemeralBaseline, sessionChanges: sessionChanges),
            on: footing)
        if origin == .newWork, kind.operationKind.supersedesFailure { failure = nil }
    }

    /// Marks a Force Stop, which resolves `outcome`, in flight on the session
    /// whose guest has executed: a settled session is the Force Stop's to hold
    /// from here, and an operation's stays that operation's. Changes nothing
    /// with no such session.
    mutating func forceStop(_ outcome: VMOutcome) {
        switch state {
        case .settled(.live(let session)):
            state = .forceStopping(session, outcome)
        case .operating(let operation, .live(let session, _)):
            state = .operating(operation, on: .live(session, stop: .forceStop(outcome)))
        case .settled(.rests), .operating, .forceStopping, .removed:
            break
        }
    }

    /// Sets the stop in flight on the session an operation with a body holds
    /// — on one whose guest no call has reported executing, only the
    /// operation's own.
    mutating func setOperationStop(_ stop: VMSessionStop?) {
        switch state {
        case .operating(let operation, .live(let session, _)):
            state = .operating(operation, on: .live(session, stop: stop))
        case .operating(let operation, .unstarted(let id, let rest, _)):
            let own: VMOutcome?
            switch stop {
            case .byOperation(let outcome)?: own = outcome
            case nil: own = nil
            case .forceStop?: return
            }
            state = .operating(operation, on: .unstarted(id, over: rest, stop: own))
        case .settled, .operating, .forceStopping, .removed:
            return
        }
    }

    /// Records what the operation holding the VM has done to its session's
    /// changes.
    mutating func recordSessionChanges(_ changes: VMSessionChanges) {
        guard case .operating(var operation, let footing) = state else { return }
        operation.sessionChanges = changes
        state = .operating(operation, on: footing)
    }

    /// Binds session `id`, whose guest has not executed, to the operation
    /// holding the VM, over the rest it stands on. Changes nothing while the
    /// operation holds a session whose guest has executed.
    mutating func bind(_ id: UUID) {
        guard case .operating(let operation, let footing) = state else { return }
        let rest: Rest
        switch footing {
        case .rests(let standing), .unstarted(_, let standing, _): rest = standing
        case .ended: rest = .stopped
        case .live: return
        }
        state = .operating(operation, on: .unstarted(id, over: rest, stop: nil))
    }

    /// Records the operation's session ended the way `end` says, keeping the
    /// operation.
    mutating func endSession(_ end: VMSessionEnd) {
        guard case .operating(let operation, _) = state else { return }
        state = .operating(operation, on: .ended(end))
        recordFailure(of: end)
    }

    /// Rests the VM at `rest` as the live session nothing holds ends the way
    /// `end` says.
    mutating func settledSessionEnded(_ end: VMSessionEnd, resting rest: Rest) {
        guard case .settled(.live) = state else { return }
        state = .settled(.rests(rest))
        recordFailure(of: end)
    }

    /// Records the failure a session's end is: Virtualization stopping it
    /// with an error.
    private mutating func recordFailure(of end: VMSessionEnd) {
        guard case .stoppedWithError(let message) = end else { return }
        failure = VMFailure(sessionStoppedWithError: message)
    }

    /// Records whether a graceful shutdown request is being sent to session
    /// `id`, while it is the session whose guest has executed.
    mutating func markStopRequest(_ inFlight: Bool, on id: UUID) {
        guard session?.id == id else { return }
        changeSession { $0.stopRequestInFlight = inFlight }
    }

    /// Records the guest of the operation's session as executing, as the
    /// call `execution` was minted for has just returned: a bring-up's
    /// session, its first execution, which moves it into the standing, or a
    /// paused session the operation holds — the session `sessionID` names,
    /// or whichever the operation holds when `nil`. Changes nothing once the
    /// operation holds no such session.
    mutating func guestExecuted(_ execution: borrowing VMGuestExecution, in sessionID: UUID?) {
        guard case .operating(let operation, let footing) = state else { return }
        switch footing {
        case .unstarted(let id, _, let stop) where sessionID == nil || id == sessionID:
            state = .operating(
                operation,
                on: .live(Session(firstExecutionOf: id, execution), stop: stop.map(VMSessionStop.byOperation)))
        case .live(let session, _) where (sessionID == nil || session.id == sessionID) && session.guest == .paused:
            changeSession { $0.guest = .executing }
        case .rests, .unstarted, .ended, .live:
            break
        }
    }

    /// Records the guest of the operation's session as paused, as the call
    /// `pause` was minted for has just returned — the session `sessionID`
    /// names, or whichever the operation holds when `nil`. Changes nothing
    /// once the operation holds no such session.
    mutating func guestPaused(_ pause: borrowing VMGuestPause, in sessionID: UUID?) {
        guard case .operating(_, .live(let session, _)) = state, sessionID == nil || session.id == sessionID,
            session.guest == .executing
        else { return }
        changeSession { $0.guest = .paused }
    }

    /// Changes the session whose guest has executed where the state holds it.
    private mutating func changeSession(_ change: (inout Session) -> Void) {
        switch state {
        case .settled(.live(var session)):
            change(&session)
            state = .settled(.live(session))
        case .operating(let operation, .live(var session, let stop)):
            change(&session)
            state = .operating(operation, on: .live(session, stop: stop))
        case .forceStopping(var session, let outcome):
            change(&session)
            state = .forceStopping(session, outcome)
        case .settled(.rests), .operating, .removed:
            break
        }
    }
}

extension VMLifecycle: Equatable {
    package static func == (lhs: VMLifecycle, rhs: VMLifecycle) -> Bool {
        lhs.state == rhs.state && lhs.failure == rhs.failure
            && lhs.owed.map(\.work) == rhs.owed.map(\.work)
            && lhs.owed.map(\.scope) == rhs.owed.map(\.scope)
            && zip(lhs.owed, rhs.owed).allSatisfy { $0.outcome === $1.outcome }
    }
}

// MARK: - Operation

/// The one long operation holding a VM.
///
/// Made only here: by ``VMLifecycle/begin(_:origin:outcome:restoresEphemeralBaseline:sessionChanges:)``
/// from where the VM is settled, and as the reading of a Force Stop holding
/// the VM (``VMLifecycle/operation``).
package struct VMOperation: Sendable, Equatable {
    let kind: VMOperationKind

    /// Where the VM was settled when the operation was admitted — what a
    /// request during it is classified against while its session stands
    /// (``VMLifecycle/settledBasis(slotOnDisk:)``), and where an ending
    /// ``VMOperationRest/asStarted`` returns it.
    let admittedFrom: VMLifecycle.Settled

    /// What a caller joining the operation awaits.
    let outcome: VMOutcome

    /// Whether this is a revert to the VM's Ephemeral baseline, however it was
    /// asked for — what a request carrying the guest's files forward waits out
    /// rather than being refused as busy.
    let restoresEphemeralBaseline: Bool

    /// What the operation has done to its VM's session changes so far, which
    /// its ending settles (``VMHostState/hasUnsettledSession``).
    fileprivate(set) var sessionChanges: VMSessionChanges

    fileprivate init(
        kind: VMOperationKind, admittedFrom: VMLifecycle.Settled, outcome: VMOutcome,
        restoresEphemeralBaseline: Bool, sessionChanges: VMSessionChanges
    ) {
        self.kind = kind
        self.admittedFrom = admittedFrom
        self.outcome = outcome
        self.restoresEphemeralBaseline = restoresEphemeralBaseline
        self.sessionChanges = sessionChanges
    }

    /// The Force Stop terminating `session`, resolving `outcome`.
    fileprivate init(forceStopping session: VMLifecycle.Session, outcome: VMOutcome) {
        self.init(
            kind: .forceStopping, admittedFrom: .live(session.guest), outcome: outcome,
            restoresEphemeralBaseline: false, sessionChanges: .untouched)
    }
}

extension VMRestWithoutSlot {
    /// Where the VM rests: suspended while the slot is on disk, this rest
    /// otherwise.
    func rest(slotOnDisk: Bool) -> VMLifecycle.Rest {
        guard !slotOnDisk else { return .suspended }
        switch self {
        case .stopped: return .stopped
        case .initialBoot: return .initialBoot
        }
    }
}

// MARK: - Failure

/// A failure of a VM, as the step that saw it recorded it
/// (``VMLifecycle/failure``).
///
/// Equal by identity: each failure is recorded once, so a reader comparing two
/// records tells a new failure from one it already saw.
struct VMFailure: Sendable, Equatable {
    /// What failed.
    enum Cause: Sendable {
        /// An operation run for `verb` ended with `error`.
        case operation(VMFailingVerb, error: any Error)
        /// Virtualization stopped the VM's session with an error described by
        /// `message`.
        case sessionStoppedWithError(message: String)
    }

    let id = UUID()
    let cause: Cause

    /// Virtualization stopping the VM's session with an error described by
    /// `message`.
    init(sessionStoppedWithError message: String) {
        cause = .sessionStoppedWithError(message: message)
    }

    /// The operation run for `verb` ending with `error` — `nil` for a cancel,
    /// which nobody's attempt failed by, and for a refusal, after which
    /// nothing about the VM moved.
    init?(_ verb: VMFailingVerb, error: any Error) {
        guard !(error is CancellationError), !(error is VMAdmissionRefusal) else { return nil }
        cause = .operation(verb, error: error)
    }

    /// The failure as every surface reports it.
    var report: VMFailureReport {
        switch cause {
        case .operation(let verb, let error):
            VMFailureReport(kind: verb.failureKind, message: error.localizedDescription)
        case .sessionStoppedWithError(let message):
            VMFailureReport(kind: .stoppedWithError, message: message)
        }
    }

    static func == (lhs: VMFailure, rhs: VMFailure) -> Bool { lhs.id == rhs.id }
}

/// A verb whose operation records its failure (``VMOperationKind/recordedFailureVerb``).
enum VMFailingVerb: Sendable, Equatable {
    /// A guest start or setup.
    case start
    /// A restore or hot resume.
    case resume
    /// A save.
    case suspend

    /// The verb the caller asked for.
    var verb: VMVerb {
        switch self {
        case .start: .start
        case .resume: .resume
        case .suspend: .suspend
        }
    }

    /// What failed, as every surface names it.
    var failureKind: VMFailureKind {
        switch self {
        case .start: .start
        case .resume: .resume
        case .suspend: .suspend
        }
    }
}

extension VMOperationKind {
    /// The verb whose work this is when its failure is recorded
    /// (``VMLifecycle/failure``) — Start for a guest start or setup, Resume
    /// for a restore or hot resume, Suspend for a save — and `nil` for any
    /// other operation.
    var recordedFailureVerb: VMFailingVerb? {
        switch self {
        case .bringUp(.guestStart(.starting)), .bringUp(.settingUp):
            .start
        case .bringUp(.guestStart(.restoringSavedState)), .resuming:
            .resume
        case .saving:
            .suspend
        case .bringUp(.reverting), .pausing, .capturingSnapshot, .deletingSnapshot,
            .attachingUSB, .detachingUSB, .reconcilingMedia, .forceStopping, .discardingSavedState,
            .deleting, .creatingStorageDisk, .removingStorageDisk, .creatingRemovableMedia, .copyingOut:
            nil
        }
    }

    /// Whether committing this operation as new work clears the failure the
    /// VM holds: one whose own failure would be recorded, which either does
    /// what the failed attempt did not or records its own, and a revert, which
    /// brings the VM up from a snapshot's files and saved state in place of
    /// what the failure left.
    var supersedesFailure: Bool {
        recordedFailureVerb != nil || isRevert
    }
}

#if DEBUG
extension VMLifecycle {
    /// A VM placed at `state`, owed nothing; tests only.
    init(state: State) {
        self.state = state
    }
}

extension VMLifecycle.Session {
    /// A session whose guest has executed, now `guest`, placed by a test
    /// with no platform call behind it; tests only.
    init(placedForTesting id: UUID, guest: Guest) {
        self.id = id
        self.guest = guest
    }
}
#endif
