import Foundation

/// Work Kernova owes one VM, which runs once the VM is free — the Ephemeral
/// baseline revert a session's end owes, a paired accessory's attach, a
/// Restart's boot owed to its session's end.
///
/// Queued on the VM's ``VMActivity`` by ``VMActivity/follow(_:)``, or returned
/// by a hook the activity fires inside a commit step, and admitted only by the
/// activity: at once on a settled VM, and otherwise in the step that frees it
/// — or, for one owed to a session's end, the step that settles the VM once
/// that session is gone — before any other request can be decided against it.
@MainActor
struct VMFollowUp {
    /// When a follow-up is owed, and how long it stays owed.
    enum Scope: Sendable, Equatable {
        /// Once the VM is free, until the VM is removed.
        case vm
        /// Once the VM is free, until the session `id` names ends.
        case session(UUID)
        /// Once the session `id` names has ended: admitted by the step that
        /// settles the VM after it, before anything else
        /// (``VMActivity/follow(_:)``).
        case afterSession(UUID)
    }

    /// What a follow-up does, so a surface can name the work owed.
    enum Work: Sendable, Equatable {
        /// A Start someone asked for, or a group action's start turn.
        case start
        /// A Restart's boot, owed to its session's end.
        case restartBoot
        /// The return to the Ephemeral Mode baseline a session's end owes.
        case ephemeralBaselineRevert
        /// The pause before the host sleeps.
        case sleepPause
        /// The resume after the host wakes of a guest its sleep paused.
        case wakeResume
        /// The removable-media reconcile an edit owes a live session.
        case mediaReconcile
        /// The automatic pass-through of the host USB accessory
        /// `registryID` names.
        case accessoryAttach(registryID: UInt64)
        /// A request someone made, waiting out the VM's return to its
        /// Ephemeral baseline.
        case afterRestoration(Waiting)
    }

    /// A request that waits out a VM's return to its Ephemeral baseline.
    enum Waiting: Sendable, Equatable {
        case start(recovery: Bool)
        case resume
        case takeSnapshot
        case clone

        /// The request the waiting follow-up makes of admission: one a second
        /// of the same joins (``VMFollowUp/request``), `nil` for a snapshot
        /// or a clone, of which each asked for is its own.
        var request: VMAdmission.Request? {
            switch self {
            case .start(let recovery): .start(recovery: recovery)
            case .resume: .resume
            case .takeSnapshot, .clone: nil
            }
        }
    }

    /// Where a follow-up drains among the others queued with it: every
    /// restoration before any ordinary one, and each rank in arrival order.
    enum Rank: Sendable, Comparable {
        /// Puts the VM back into a state it owes before anything else runs on
        /// it — the Ephemeral baseline revert.
        case restoration
        case ordinary
    }

    let scope: Scope
    let rank: Rank
    let work: Work

    /// The request the follow-up makes of admission, when it is known before
    /// the follow-up drains; `nil` otherwise.
    ///
    /// A follow-up the VM is free for that names one joins, taking its
    /// outcome, rather than queueing: an operation holding the VM that
    /// admission says the request joins, or a follow-up already queued with
    /// the same request and scope. So one request is queued at most once,
    /// whichever path sends it.
    let request: VMAdmission.Request?

    /// What the follow-up's operation resolves when it ends, or the refusal
    /// that ended the follow-up without running it — made before it is
    /// queued, so its owner can await it from the start.
    let outcome: VMOutcome

    /// Decides the follow-up against the VM as it stands and, when admitted,
    /// launches its operation to resolve the outcome it is handed; throws the
    /// refusal otherwise, which the drain resolves the outcome with.
    let admit: @MainActor (VMOutcome) throws -> Void

    init(
        scope: Scope, rank: Rank, work: Work, request: VMAdmission.Request? = nil,
        outcome: VMOutcome = VMOutcome(),
        admit: @escaping @MainActor (VMOutcome) throws -> Void
    ) {
        self.scope = scope
        self.rank = rank
        self.work = work
        self.request = request
        self.outcome = outcome
        self.admit = admit
    }

    /// This follow-up, owed from now on as `scope` says.
    func rescoped(_ scope: Scope) -> VMFollowUp {
        VMFollowUp(
            scope: scope, rank: rank, work: work, request: request, outcome: outcome, admit: admit)
    }

    /// Hands `report` how the follow-up failed once its outcome resolves —
    /// the one filter every owner reports through, each over its own
    /// channel.
    ///
    /// Silent for the endings that are not failures of the work: the VM was
    /// removed, the app is terminating, the follow-up was withdrawn or
    /// cancelled, or the session it was scoped to is gone.
    func reportingFailure(_ report: @escaping @MainActor (any Error) -> Void) -> VMFollowUp {
        let outcome = outcome
        let scope = scope
        Task { @MainActor in
            do {
                try await outcome.value()
            } catch {
                guard Self.isReportable(error, scope: scope) else { return }
                report(error)
            }
        }
        return self
    }

    /// Whether a follow-up scoped to `scope` that ended with `error` failed in
    /// a way its owner reports.
    static func isReportable(_ error: any Error, scope: Scope) -> Bool {
        if error is CancellationError { return false }
        guard let refused = error as? VMAdmissionRefusal else { return true }
        switch refused.refusal {
        case .removed, .terminating:
            return false
        case .invalidState:
            switch scope {
            case .vm: return true
            case .session, .afterSession: return false
            }
        case .busy, .identityConflict, .accessoryHeld, .usbPassthroughUnavailable, .heldByAnotherCopy,
            .takesStoppedVM, .ephemeralBaselineUnreadable, .symbolicLinkInBundle, .stopRequestInFlight,
            .guestPaused, .noNetworkDevice, .bundleNotAtItsPath:
            return true
        }
    }
}
