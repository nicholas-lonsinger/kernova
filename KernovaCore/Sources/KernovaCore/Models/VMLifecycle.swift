import Foundation

/// A VM's lifecycle as one value — where it rests, the live session it holds
/// and what that session's guest is doing, the operation holding it, the work
/// Kernova owes it, and whether it was removed — each held in one place,
/// whatever else holds the VM: the session is in ``session`` whether or not an
/// operation holds it.
///
/// Every reader of a VM's state reads one of three things, each with one home:
/// what is true now — a fact here; whether something may happen now —
/// admission (``VMAdmission``, ``VMCapabilityCatalog``); and what to show —
/// ``VMLifecyclePhase/status`` and the projections beside it, which display
/// code alone reads.
package struct VMLifecycle: Sendable, Equatable {
    /// Where a VM with no live session rests.
    package enum Rest: Sendable, Equatable {
        case stopped
        /// In the library but never booted: Start runs the guest setup first.
        case neverBooted
        case failed(message: String)
        /// Suspended to disk, its guest's memory in the bundle's suspend slot.
        case suspended
    }

    /// A live session: a `VZVirtualMachine` in memory.
    package struct Session: Sendable, Equatable {
        package let id: UUID
        package let guest: VMGuestRunState
        /// The stop sent to the session, while one is in flight.
        package let stop: VMSessionStop?
        /// Whether a graceful shutdown request to the session's guest is being
        /// sent (``VMActivity/requestStop(_:)``).
        package let stopRequestInFlight: Bool
        fileprivate let runs: Bool
    }

    /// Where the VM rests: `nil` while a session is live, and once removed.
    package let rest: Rest?
    package let session: Session?
    /// The operation holding the VM, as its own kind declares it, whatever its
    /// session is doing.
    package let operation: VMOperationKind?
    /// What Kernova owes the VM, each piece of work as it is queued.
    let owed: [VMOwedWork]
    /// Evicted from the library.
    package let isRemoved: Bool

    /// The lifecycle `phase` stores, owing `owed`, with a graceful stop
    /// request being sent to the session `stopRequestSession` names.
    init(phase: VMLifecyclePhase, owed: [VMOwedWork], stopRequestSession: UUID?) {
        self.owed = owed
        isRemoved = phase == .removed
        operation = phase.operation?.kind
        let live = phase.liveSession
        session = live.map {
            Session(
                id: $0.id, guest: $0.guest, stop: $0.stop, stopRequestInFlight: $0.id == stopRequestSession,
                runs: $0.guestRuns)
        }
        rest = live == nil ? Self.rest(of: phase) : nil
    }

    /// Where `phase` rests while it holds no session.
    private static func rest(of phase: VMLifecyclePhase) -> Rest? {
        switch phase {
        case .stopped: .stopped
        case .initialBoot: .neverBooted
        case .failed(let message): .failed(message: message)
        case .suspended: .suspended
        case .running, .livePaused, .removed: nil
        case .operating(let operation):
            switch operation.sessionState {
            case .none: rest(of: operation.startedFrom)
            // Whether a suspend slot outlived the session is a bundle fact no
            // phase holds; the operation's ending settles on it.
            case .ended(let end): rest(of: end.rest.phase(slotOnDisk: false))
            case .live: nil
            }
        }
    }

    // MARK: - Facts

    /// Whether the session's guest is executing.
    package var guestIsExecuting: Bool { session?.guest == .executing }

    /// Whether the session's guest is paused after having executed, whoever
    /// paused it: its agents run nothing, and Virtualization refuses it a
    /// shutdown request.
    package var guestIsPaused: Bool { session?.guest == .paused }

    /// Whether a stop is in flight on the session.
    package var stopIsPending: Bool { session?.stop != nil }

    /// Whether the guest executes with no stop pending on its session
    /// (``VMOperationSession/guestRuns``).
    package var guestRuns: Bool { session?.runs ?? false }

    /// Whether nothing is live, nothing holds the VM, and it is in the
    /// library — where a bring-up begins.
    package var isAtRest: Bool { rest != nil && operation == nil }

    /// Whether a restart is owed to the live session's end: a Restart,
    /// Restart Anyway or Force Restart admitted on it that nothing has
    /// withdrawn.
    package var restartPending: Bool {
        guard let id = session?.id else { return false }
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
            switch operation.declaration.quit {
            case .waitOut: return .waitsOut
            case .interrupt: return .interrupts
            // Synchronous: no quit lands while it holds the VM.
            case .notApplicable: return .rests
            }
        }
        return session.map { .savesSession($0.id) } ?? .rests
    }
}

/// One piece of work Kernova owes a VM (``VMFollowUp``), as a read names it.
struct VMOwedWork: Sendable, Equatable {
    let work: VMFollowUp.Work
    let scope: VMFollowUp.Scope
    let outcome: VMOutcome
}
