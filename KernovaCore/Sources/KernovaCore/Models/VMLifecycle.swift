import Foundation

/// A VM's lifecycle — the one value ``VMActivity`` stores, which every reader
/// of the VM's state reads and admission decides over: where the VM stands
/// (``standing``), the operation holding it (``operation``), and the work
/// Kernova owes it (``owed``).
///
/// A session whose guest has executed is in ``standing`` whether or not an
/// operation holds it. A bring-up's session before its guest first executes
/// is the operation's alone (``VMOperation/SessionOffStanding/unstarted(_:)``),
/// so no VM rests on a session whose guest never ran.
///
/// A VM's state is read as one of three things, each with one home: what is
/// true now — a fact here; whether something may happen now — admission
/// (``VMAdmission``, ``VMCapabilityCatalog``); and what to show — the
/// projection in `VMLifecycle+Display.swift`.
package struct VMLifecycle: Sendable {
    /// Where a VM rests with nothing live.
    package enum Rest: Sendable, Equatable {
        /// Powered off, with no saved state to come back on.
        case stopped
        /// In the library but never booted — Start runs the guest setup first.
        case initialBoot
        /// The last operation failed permanently. `message` is what the error
        /// banner and the status tooltip read, so it cannot survive the move
        /// to any other rest.
        case failed(message: String)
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

    /// Where a VM stands, whatever operation holds it.
    package enum Standing: Sendable, Equatable {
        /// Nothing is live: the rest the VM is settled at, or — while an
        /// operation holds it — the rest it was admitted at, or the one its
        /// session's end left.
        case rests(Rest)
        /// A session whose guest has executed: a `VZVirtualMachine` in memory.
        case live(Session)
        /// Evicted from the library; admits nothing.
        case removed
    }

    /// A live session whose guest has executed.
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
        /// The stop sent to the session while one is in flight.
        var stop: VMSessionStop?
        /// Whether a graceful shutdown request to the session's guest is being
        /// sent (``VMActivity/requestStop(_:)``).
        package var stopRequestInFlight = false

        /// The session `id` names, whose guest the call `execution` was minted
        /// for has just had execute for the first time.
        fileprivate init(firstExecutionOf id: UUID, _ execution: borrowing VMGuestExecution) {
            self.id = id
            self.guest = .executing
        }

        /// The outcome of the Force Stop terminating this session, while one
        /// is in flight; admission refuses new work on the session meanwhile.
        var stopping: VMOutcome? {
            guard case .forceStop(let outcome) = stop else { return nil }
            return outcome
        }
    }

    /// A VM's standing with nothing holding it, the session's identity and
    /// stop set aside — what a settled request is decided against, and what
    /// an operation records it was admitted from.
    package enum Settled: Sendable, Equatable {
        case rests(Rest)
        case live(Session.Guest)
        case removed
    }

    package internal(set) var standing: Standing
    package internal(set) var operation: VMOperation?
    /// What Kernova owes the VM: the follow-ups the VM is free for —
    /// restorations first, each rank in arrival order — and, among them in
    /// arrival order, the boots owed to a session's end
    /// (``VMFollowUp/Scope/afterSession(_:)``), which the drain passes over.
    ///
    /// An admission resolving the outcome of a boot owed to a session that has
    /// ended is that boot's own, and the only one that carries the session's
    /// changes forward.
    var owed: [VMFollowUp] = []

    /// A VM resting at `rest`, holding nothing and owed nothing.
    init(rest: Rest) {
        standing = .rests(rest)
    }

    init(standing: Standing, operation: VMOperation?) {
        self.standing = standing
        self.operation = operation
    }

    // MARK: - Facts

    /// The session whose guest has executed, whether or not an operation
    /// holds it.
    package var session: Session? {
        guard case .live(let session) = standing else { return nil }
        return session
    }

    /// The identity of the session in memory — one whose guest has executed,
    /// or a bring-up's before it has — the token every asynchronous hand-off
    /// and delivered event carries, so one raised against a released session
    /// is dropped. A `VZVirtualMachine` is in memory exactly while this is
    /// non-`nil`.
    package var sessionID: UUID? {
        if let session { return session.id }
        guard case .unstarted(let id)? = operation?.sessionOffStanding else { return nil }
        return id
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
    package var guestRuns: Bool { session.map { $0.guest == .executing && $0.stop == nil } ?? false }

    /// Whether nothing holds the VM — at rest, live, or removed.
    var isSettled: Bool { operation == nil }

    /// Whether nothing holds the VM and nothing is live in it — what a
    /// bring-up begins from.
    package var isAtRest: Bool {
        guard operation == nil, case .rests = standing else { return false }
        return true
    }

    /// Whether the VM has been evicted from the library.
    var isRemoved: Bool { standing == .removed }

    /// Where the VM stands with the session's identity and stop set aside.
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
        return session?.stopping == nil ? operation.kind : .forceStopping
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
        if case .ended(let end)? = operation.sessionOffStanding {
            return .rests(end.rest.rest(slotOnDisk: slotOnDisk))
        }
        if session?.stopping != nil {
            return .rests(VMSessionEnd.poweredOff.rest.rest(slotOnDisk: slotOnDisk))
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
        standing = .removed
        operation = nil
    }

    /// Records the guest of the operation's session as executing, as the
    /// call `execution` was minted for has just returned: a bring-up's
    /// session, its first execution, which moves it into ``standing``, or a
    /// paused session the operation holds — the session `sessionID` names,
    /// or whichever the operation holds when `nil`. Changes nothing once the
    /// operation holds no such session.
    mutating func guestExecuted(_ execution: borrowing VMGuestExecution, in sessionID: UUID?) {
        guard var operation else { return }
        if case .unstarted(let id)? = operation.sessionOffStanding, sessionID == nil || id == sessionID {
            operation.sessionOffStanding = nil
            self.operation = operation
            standing = .live(Session(firstExecutionOf: id, execution))
        } else if var session, sessionID == nil || session.id == sessionID, session.guest == .paused {
            session.guest = .executing
            standing = .live(session)
        }
    }

    /// Records the guest of the operation's session as paused, as the call
    /// `pause` was minted for has just returned — the session `sessionID`
    /// names, or whichever the operation holds when `nil`. Changes nothing
    /// once the operation holds no such session.
    mutating func guestPaused(_ pause: borrowing VMGuestPause, in sessionID: UUID?) {
        guard operation != nil, var session, sessionID == nil || session.id == sessionID,
            session.guest == .executing
        else { return }
        session.guest = .paused
        standing = .live(session)
    }
}

extension VMLifecycle: Equatable {
    package static func == (lhs: VMLifecycle, rhs: VMLifecycle) -> Bool {
        lhs.standing == rhs.standing && lhs.operation == rhs.operation
            && lhs.owed.map(\.work) == rhs.owed.map(\.work)
            && lhs.owed.map(\.scope) == rhs.owed.map(\.scope)
            && zip(lhs.owed, rhs.owed).allSatisfy { $0.outcome === $1.outcome }
    }
}

extension VMRestPhase {
    /// Where the VM rests: suspended while the slot is on disk, this rest
    /// otherwise.
    func rest(slotOnDisk: Bool) -> VMLifecycle.Rest {
        guard !slotOnDisk else { return .suspended }
        switch self {
        case .stopped: return .stopped
        case .initialBoot: return .initialBoot
        case .failed(let message): return .failed(message: message)
        }
    }
}

#if DEBUG
extension VMLifecycle.Session {
    /// A session whose guest has executed, now `guest`, placed by a test
    /// with no platform call behind it; tests only.
    init(placedForTesting id: UUID, guest: Guest, stop: VMSessionStop? = nil) {
        self.id = id
        self.guest = guest
        self.stop = stop
    }
}
#endif
