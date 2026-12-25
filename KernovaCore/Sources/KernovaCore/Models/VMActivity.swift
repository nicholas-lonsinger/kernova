import Foundation
import KernovaCommandModel
import KernovaLogging

/// Where a VM is in its lifecycle, the live session it holds, and the one
/// place any request on it is admitted and committed.
///
/// The only writer of ``lifecycle`` and ``sessionContext``, each write one
/// synchronous step, so no decision can read a lifecycle another request is
/// about to replace. Where the VM is and what holds it move only through
/// ``commit(_:)``; what the VM is owed and a stop request's mark are written
/// beside it, and move the VM nowhere.
///
/// Also the only holder of the VM's bundle run lock, which it holds exactly
/// while the VM is neither at rest nor removed: ``admit(_:origin:identity:outcome:)``
/// takes it as an operation leaves rest, and the tail of every ending lets it
/// go once the VM rests again, so no other copy of Kernova acts on a VM this
/// one holds.
///
/// And the only writer of the work owed to the VM, its queue of
/// ``VMFollowUp``s (``VMLifecycle/owed``). One the VM is free for is queued outside a commit step only
/// while an operation holds the VM: it drains at once on a settled VM, and the
/// tail of every step that settles the VM drains the rest — so a queued
/// follow-up always gets the freed VM before any other request can be decided
/// against it. One owed to a session's end waits for that end.
@MainActor
@Observable
package final class VMActivity {
    /// The VM this activity belongs to, which every context and permit it
    /// mints names.
    ///
    /// Set by the owner as it is created.
    @ObservationIgnored weak var owner: VMInstance?

    /// This VM's lifecycle — the one value every reader of its state reads.
    package private(set) var lifecycle: VMLifecycle

    /// Counts every commit of where the VM stands and what holds it
    /// (``commit(_:)``), so a reader can tell the VM moved even when an
    /// operation left it where it was admitted.
    private(set) var stateCommits = 0

    /// Everything scoped to the current `VZVirtualMachine`'s lifetime, bound to
    /// the session ``VMLifecycle/sessionID`` names.
    private(set) var sessionContext: VMSessionContext?

    /// The live VM's isolation domain — the only type that calls into the
    /// `VZVirtualMachine` and its device objects.
    var session: (any VMSessionOperating)? { sessionContext?.session }

    /// Whose copy of Kernova holds the VM's bundle run lock, as this copy last
    /// learned it — written only through ``setHold(_:)``.
    @ObservationIgnored private var hold: VMRunLockHold = .none

    /// Whether this copy holds the VM's bundle run lock: exactly while the VM
    /// is neither at rest nor removed.
    var holdsRunLock: Bool { hold.isThisCopy }

    /// Whether this copy last found another copy of Kernova holding the VM's
    /// run lock — by a lock attempt, a probe or a refused write — only ever
    /// while the VM is at rest here, and until that copy lets go of it.
    var heldByAnotherCopy: Bool {
        access(keyPath: \.heldByAnotherCopy)
        return hold.isAnotherCopy
    }

    private let logger = KernovaLogger(subsystem: "app.kernova", category: "VMActivity")

    /// An activity resting at `rest`.
    init(rest: VMLifecycle.Rest) {
        lifecycle = VMLifecycle(rest: rest)
    }

    private var name: String { owner?.name ?? "" }

    // MARK: - Hooks

    /// Fired when a VM at rest is found with a session's changes unsettled
    /// (``VMHostState/hasUnsettledSession``) while no session of it is live in
    /// any copy, answering the baseline revert an Ephemeral Mode VM owes, whose
    /// landing clears the marker — and nothing for any other VM, whose marker
    /// is then cleared (``settlement(restoring:)``).
    ///
    /// Wired by `VMLibrary.wireHooks(for:)`.
    @ObservationIgnored var onUnsettledSession: (@MainActor () -> [VMFollowUp])?

    /// Fired once per session, on the edge where its guest first executes,
    /// answering the follow-ups the edge owes — each queued for the session
    /// and admitted once the VM is free.
    ///
    /// Wired by `VMLibrary.wireHooks(for:)`.
    @ObservationIgnored var onSessionStarted: (@MainActor () -> [VMFollowUp])?

    /// Fired when this copy lets go of the run lock with the VM at rest —
    /// the end of every hold an operation took — so the bundle, which no
    /// read touches while held, is read again.
    ///
    /// Wired by `VMLibrary.wireHooks(for:)`.
    @ObservationIgnored var onRunLockReleased: (@MainActor () -> Void)?

    /// Fired when a look that reads nothing on the main actor finds another
    /// copy of Kernova no longer holding the VM it was reported holding, to
    /// ask for a catch-up read of the bundle off the main actor.
    ///
    /// Wired by `VMLibrary.wireHooks(for:)`.
    @ObservationIgnored var onCatchUpOwed: (@MainActor () -> Void)?

    /// Fired once for each session of this VM that ends because
    /// Virtualization stopped it with an error, with the error's description,
    /// wherever the VM goes on to rest.
    ///
    /// Wired by `VMLibrary.wireHooks(for:)`.
    @ObservationIgnored var onSessionStoppedWithError: (@MainActor (_ message: String) -> Void)?

    /// Runs at an operation's ending commit, after the VM rests and before
    /// the outcome resolves, answering the follow-ups the ending owes.
    typealias WhenEnded = @MainActor (Result<Void, any Error>) -> [VMFollowUp]

    // MARK: - Follow-ups

    /// Whether `followUp` is one the VM's drain admits once it is free, rather
    /// than one owed to a session's end.
    private static func waitsForFreeVM(_ followUp: VMFollowUp) -> Bool {
        switch followUp.scope {
        case .vm, .session: true
        case .afterSession: false
        }
    }

    /// Whether `boot` is still owed to the end of the session it continues —
    /// neither admitted nor withdrawn.
    func owes(_ boot: VMFollowUp) -> Bool {
        lifecycle.owed.contains {
            guard case .afterSession = $0.scope else { return false }
            return $0.outcome === boot.outcome
        }
    }

    /// Owes `followUp` to this VM and, on a settled VM, drains what is owed at
    /// once.
    ///
    /// One scoped to a session that is no longer live ends refused as
    /// ``VMAdmission/Refusal/invalidState`` without being queued, and one the
    /// operation holding the VM joins, or one making the request a queued
    /// follow-up already makes, takes that outcome instead.
    ///
    /// One owed to the end of a session (``VMFollowUp/Scope/afterSession(_:)``)
    /// is that session's continuation: the step that settles the VM once the
    /// session is gone admits it before anything else, and the session's
    /// changes pass to the session it brings up unsettled
    /// (``VMSessionChanges/carried``) — so that end owes an Ephemeral Mode VM
    /// no baseline revert, however the session ends. Another end someone asks
    /// for, admitted on the session — a stop (``requestStop(_:)``,
    /// ``forceStop(_:)``), a suspend or a revert
    /// (``admit(_:origin:identity:outcome:)``) — first withdraws it, and so
    /// does ``cancelRestart()``, which sends the guest nothing. Continuations
    /// owed to one end are tried in arrival order until one holds the VM, and
    /// the rest are queued behind it, where the boot they request joins it.
    /// An end none of them is admitted at settles as every other end does.
    func follow(_ followUp: VMFollowUp) {
        enqueue([followUp])
        drain()
    }

    /// Takes `followUp` off what this VM owes, resolving its outcome with
    /// `CancellationError` — answering whether it did, which it does not once
    /// the follow-up has been admitted.
    @discardableResult
    func withdraw(_ followUp: VMFollowUp) -> Bool {
        guard let index = lifecycle.owed.firstIndex(where: { $0.outcome === followUp.outcome }) else { return false }
        lifecycle.owed.remove(at: index).outcome.resolve(.failure(CancellationError()))
        return true
    }

    /// Withdraws every continuation owed to the session `sessionID` names,
    /// ending each with `withdrawal`.
    private func withdrawContinuations(of sessionID: UUID, _ withdrawal: VMRestartWithdrawn) {
        let withdrawn = lifecycle.owed.filter { $0.scope == .afterSession(sessionID) }
        guard !withdrawn.isEmpty else { return }
        lifecycle.owed.removeAll { $0.scope == .afterSession(sessionID) }
        for boot in withdrawn { boot.outcome.resolve(.failure(withdrawal)) }
        logger.log(
            .notice,
            "The restart waiting on the session of '\(self.name, privacy: .public)' was withdrawn: \(String(describing: withdrawal), privacy: .public)"
        )
    }

    /// Cancel Restart: withdraws every restart owed to the live session's end
    /// (``VMLifecycle/restartPending``), ending each with
    /// ``VMRestartWithdrawn/cancelled``.
    /// Nothing reaches the guest, so a shutdown request it already holds still
    /// stands, and the session's end — however it comes — settles as an end
    /// no restart is owed does.
    func cancelRestart() throws {
        try requireAdmitted(.cancelRestart)
        guard let live = liveSessionID else { throw VMAdmissionRefusal(refusal: .invalidState) }
        withdrawContinuations(of: live, .cancelled)
    }

    /// Reconnect: has the live session's attachment recovery try the network
    /// the user chose now, with a fresh series of attempts. Returns once
    /// recovery has taken the request, whatever becomes of the attach.
    func reconnectNetwork() throws {
        try requireAdmitted(.reconnectNetwork)
        sessionContext?.networkAttachmentCoordinator?.reconnect()
    }

    /// The continuations owed to sessions that are no longer live, in arrival
    /// order.
    private var continuationsDue: [VMFollowUp] {
        let live = liveSessionID
        return lifecycle.owed.filter {
            guard case .afterSession(let id) = $0.scope else { return false }
            return id != live
        }
    }

    /// Admits the continuations the sessions that are no longer live owe, in
    /// arrival order, each as the one admission carrying the ended session's
    /// changes forward, while the VM rests; once one holds the VM, the rest
    /// are queued behind it.
    private func passEndedSessions() {
        for boot in continuationsDue {
            if lifecycle.isAtRest {
                do {
                    try boot.admit(boot.outcome)
                } catch {
                    boot.outcome.resolve(.failure(error))
                }
                lifecycle.owed.removeAll { $0.outcome === boot.outcome }
            } else {
                lifecycle.owed.removeAll { $0.outcome === boot.outcome }
                enqueue([boot.rescoped(.vm)])
            }
        }
    }

    /// Whether `outcome` is the one a continuation owed to a session that has
    /// ended resolves — so the admission resolving it carries that session's
    /// changes forward rather than settling them.
    private func continuesEndedSession(_ outcome: VMOutcome) -> Bool {
        continuationsDue.contains { $0.outcome === outcome }
    }

    /// Queues `items` — each the VM is free for behind every follow-up of its
    /// rank or better, each owed to a session's end behind every other —
    /// without draining: the step that queues them drains once it has
    /// settled.
    private func enqueue(_ items: [VMFollowUp]) {
        for item in items {
            switch item.scope {
            case .vm:
                break
            case .session(let id), .afterSession(let id):
                guard id == liveSessionID else {
                    item.outcome.resolve(.failure(followUpRefusal(.invalidState, for: item)))
                    continue
                }
            }
            guard Self.waitsForFreeVM(item) else {
                lifecycle.owed.append(item)
                continue
            }
            if joinsHolder(item) || joinsQueued(item) { continue }
            let index =
                lifecycle.owed.firstIndex { Self.waitsForFreeVM($0) && $0.rank > item.rank }
                ?? lifecycle.owed.endIndex
            lifecycle.owed.insert(item, at: index)
        }
    }

    /// Admits the first follow-up the VM is free for while the VM stays
    /// settled, each decided afresh against the lifecycle it meets: an admitted
    /// follow-up holds the VM, which ends the drain, and a refused one
    /// resolves its outcome with the refusal. A removed VM refuses every one
    /// as ``VMAdmission/Refusal/removed``. Whatever the VM is free for that is
    /// still queued once a follow-up holds the VM joins it where its operation
    /// declares the join.
    private func drain() {
        while lifecycle.isSettled, let index = lifecycle.owed.firstIndex(where: Self.waitsForFreeVM) {
            let head = lifecycle.owed.remove(at: index)
            guard !lifecycle.isRemoved else {
                head.outcome.resolve(.failure(followUpRefusal(.removed, for: head)))
                continue
            }
            do {
                try head.admit(head.outcome)
            } catch {
                head.outcome.resolve(.failure(error))
            }
        }
        guard lifecycle.operation != nil else { return }
        let joined = lifecycle.owed.filter { Self.waitsForFreeVM($0) && joinsHolder($0) }.map(\.outcome)
        lifecycle.owed.removeAll { item in joined.contains { $0 === item.outcome } }
    }

    /// Hands `followUp` the outcome of the operation holding the VM when
    /// admission decides its ``VMFollowUp/request`` joins that operation,
    /// answering whether it did.
    private func joinsHolder(_ followUp: VMFollowUp) -> Bool {
        guard let request = followUp.request, let holder = lifecycle.operation,
            case .join(let running) = decide(request, posture: .commit)
        else { return false }
        running.forward(to: followUp.outcome)
        logger.log(
            .notice,
            "A follow-up on '\(self.name, privacy: .public)' joined the \(String(describing: holder.kind), privacy: .public) holding it"
        )
        return true
    }

    /// Hands `followUp` the outcome of the queued follow-up making the same
    /// ``VMFollowUp/request`` in the same scope, answering whether one was
    /// queued.
    private func joinsQueued(_ followUp: VMFollowUp) -> Bool {
        guard let request = followUp.request,
            let queued = lifecycle.owed.first(where: {
                $0.request == request && $0.scope == followUp.scope
            })
        else { return false }
        queued.outcome.forward(to: followUp.outcome)
        logger.log(
            .notice,
            "A follow-up on '\(self.name, privacy: .public)' joined the queued one making the same request"
        )
        return true
    }

    /// Ends every follow-up the VM was free for only while a session lasted,
    /// as the one live session ends.
    private func dropSessionFollowUps() {
        let dropped = lifecycle.owed.filter {
            guard case .session = $0.scope else { return false }
            return true
        }
        guard !dropped.isEmpty else { return }
        lifecycle.owed.removeAll {
            guard case .session = $0.scope else { return false }
            return true
        }
        for item in dropped {
            item.outcome.resolve(.failure(followUpRefusal(.invalidState, for: item)))
        }
    }

    private func followUpRefusal(
        _ reason: VMAdmission.Refusal, for followUp: VMFollowUp
    ) -> VMAdmissionRefusal {
        logger.log(
            .notice,
            "Dropped a follow-up scoped to \(String(describing: followUp.scope), privacy: .public) on '\(self.name, privacy: .public)': \(String(describing: reason), privacy: .public)"
        )
        return VMAdmissionRefusal(refusal: reason)
    }

    // MARK: - Lifecycle

    /// The session in memory's identity (``VMLifecycle/sessionID``).
    var liveSessionID: UUID? { lifecycle.sessionID }

    /// Whether a `VZVirtualMachine` is in memory.
    var hasLiveVirtualMachine: Bool { liveSessionID != nil }

    var holdsLiveIdentity: Bool { lifecycle.holdsLiveIdentity }

    var isAtRest: Bool { lifecycle.isAtRest }

    /// Whether this VM should keep the app alive: an operation holds it, or a
    /// `VZVirtualMachine` is in memory.
    var isKeepingAppAlive: Bool { lifecycle.operation != nil || hasLiveVirtualMachine }

    var hasActiveDisplay: Bool { lifecycle.hasActiveDisplay }

    /// Where this VM rests once nothing is live: suspended while its suspend
    /// slot is on disk, `withoutSlot` once it is not.
    func rest(withoutSlot: VMRestWithoutSlot) -> VMLifecycle.Rest {
        withoutSlot.rest(slotOnDisk: owner?.hasSaveFile == true)
    }

    // MARK: - Admission

    /// How a request on this VM is decided right now.
    ///
    /// The catalog's answers and every commit below read this, so an offer and
    /// the commit it leads to agree.
    ///
    /// A commit asks the bundle whether another copy holds it rather than
    /// reading what the last lock attempt found, and records the answer, so a
    /// hold that has since ended refuses nothing and every offer after it
    /// reads what the commit found.
    ///
    /// `identity` is what the request can do about another active VM sharing
    /// the machine identity a committed bring-up would claim; an offer checks
    /// no identity.
    package func decide(
        _ request: VMAdmission.Request, origin: VMRequestOrigin = .newWork,
        posture: VMAdmission.Posture, identity: VMIdentityOverride = .unavailable
    ) -> VMAdmission.Decision {
        decide(
            request, origin: origin, posture: posture, identity: identity,
            probingOtherCopies: posture == .commit)
    }

    /// ``decide(_:origin:posture:identity:)``, asking the bundle whether
    /// another copy holds it — and recording the answer — when
    /// `probingOtherCopies`, and reading the last recorded answer otherwise.
    private func decide(
        _ request: VMAdmission.Request, origin: VMRequestOrigin, posture: VMAdmission.Posture,
        identity: VMIdentityOverride, probingOtherCopies: Bool
    ) -> VMAdmission.Decision {
        guard let owner else { return .refuse(.invalidState) }
        if probingOtherCopies, VMAdmission.isRefusedWhileHeldByAnotherCopy(request, lifecycle: lifecycle) {
            probeOtherCopyHold()
        }
        var facts = owner.admissionFacts
        if posture == .commit,
            let kind = VMAdmission.bringUpKind(for: request, settled: lifecycle.settled, facts: facts)
        {
            if kind.runsGuest {
                facts.identityConflict = owner.identityConflict(for: kind, override: identity)
                facts.bundleSymbolicLink = owner.bundleSymbolicLink
            }
            // Read only by the decision ``admit(_:origin:identity:outcome:)``
            // makes right after re-reading the bundle, so a file repaired
            // since the last read refuses nothing.
            if !probingOtherCopies {
                facts.ephemeralBaselineUnreadable = owner.ephemeralBaselineIsUnreadable
            }
        }
        if case .operation(.attachingUSB(let registryID)) = request {
            facts.accessoryHolder = accessoryHolders?.holder(of: registryID)
        }
        if posture == .commit { facts.bundleNotAtItsPath = !owner.bundle.isAtItsPath }
        return VMAdmission.decide(
            request, origin: origin, posture: posture, lifecycle: lifecycle, facts: facts)
    }

    /// How `request` would be decided once `discard` lands — so work that
    /// follows a discard is known to be admitted before the irreversible step
    /// is taken. Only where the VM rests and the saved state the discard leaves are
    /// lifted; every other term answers as it does now, and no identity is
    /// judged.
    func decide(
        _ request: VMAdmission.Request, posture: VMAdmission.Posture,
        after discard: VMSavedStateDiscard
    ) -> VMAdmission.Decision {
        guard let owner else { return .refuse(.invalidState) }
        let landing = discard.landing
        var facts = owner.admissionFacts
        facts.hasSaveFile = landing.holdsSaveFile
        var landed = lifecycle
        if landed.isAtRest { landed.state = .settled(.rests(landing.rest)) }
        return VMAdmission.decide(request, posture: posture, lifecycle: landed, facts: facts)
    }

    /// Throws the refusal unless `request` is admitted outright, answering the
    /// VM it was admitted on.
    @discardableResult
    private func requireAdmitted(
        _ request: VMAdmission.Request, origin: VMRequestOrigin = .newWork,
        identity: VMIdentityOverride = .unavailable, probingOtherCopies: Bool = true
    ) throws -> VMInstance {
        guard let owner else { throw VMAdmissionRefusal(refusal: .invalidState) }
        switch decide(
            request, origin: origin, posture: .commit, identity: identity,
            probingOtherCopies: probingOtherCopies)
        {
        case .admit:
            return owner
        case .join:
            throw VMAdmissionRefusal(refusal: lifecycle.operation.map { .busy($0.kind) } ?? .invalidState)
        case .wait(let restoration):
            throw VMAwaitsRestoration(restoration: restoration)
        case .refuse(let reason):
            throw VMAdmissionRefusal(refusal: reason)
        }
    }

    // MARK: - Edits

    /// Admits a write of `classes` to the VM's state files and runs `write`
    /// with the permit admission minted for it.
    ///
    /// `write` is synchronous, so the lifecycle that admitted it is the one it
    /// writes under.
    @discardableResult
    func edit<T>(
        _ classes: VMEditClasses, _ write: (borrowing VMEditPermit) throws -> T
    ) throws -> T {
        let owner = try requireAdmitted(.edit(classes))
        return try write(VMEditPermit(instance: owner, authority: .edit(classes)))
    }

    // MARK: - Operations

    /// Admits `kind`, commits it, runs `body` under its context, and commits
    /// where the body leaves the VM — the whole of one operation.
    ///
    /// A body that throws rests the VM where its kind's
    /// ``VMBodyKind/restAfterFailure`` says.
    func perform<T>(
        _ kind: VMNonBringUpKind, origin: VMRequestOrigin = .newWork,
        _ body: (borrowing VMOperationContext) async throws -> VMOperationEnding<T>
    ) async throws -> T {
        try await run(.nonBringUp(kind), origin: origin, { $0 }, body)
    }

    /// ``perform(_:origin:_:)`` for the attach of the accessory `registryID`
    /// names, whose body passes it through under the reservation its
    /// admission wrote.
    func attachUSBAccessory<T>(
        _ registryID: UInt64,
        _ body: (borrowing VMUSBAttachContext) async throws -> VMOperationEnding<T>
    ) async throws -> T {
        try await run(
            .nonBringUp(.attachingUSB(registryID: registryID)), { Self.usbAttachContext(registryID, $0) },
            body)
    }

    /// The attach context for `registryID` over `operation`, whose admission
    /// reserved the accessory.
    private static func usbAttachContext(
        _ registryID: UInt64, _ operation: consuming VMOperationContext
    ) -> VMUSBAttachContext {
        let instance = operation.instance
        return VMUSBAttachContext(
            operation: operation,
            reservation: VMAccessoryReservation(registryID: registryID, instance: instance))
    }

    /// Admits `kind`, commits it, runs `body` under the context `makeContext`
    /// builds from the operation's, and commits where the body leaves the VM.
    private func run<Context: ~Copyable, T>(
        _ kind: VMBodyKind, origin: VMRequestOrigin = .newWork,
        _ makeContext: (consuming VMOperationContext) -> Context,
        _ body: (borrowing Context) async throws -> VMOperationEnding<T>
    ) async throws -> T {
        let outcome = VMOutcome()
        let context = makeContext(try admit(kind, origin: origin, outcome: outcome))
        let ending: VMOperationEnding<T>
        do {
            ending = try await body(context)
        } catch {
            ending = .failed(kind.restAfterFailure, error)
        }
        return try finish(ending, outcome: outcome).get()
    }

    /// ``perform(_:origin:_:)`` for an operation no caller waits on: admitted and
    /// committed before this returns, its body run in a task the operation
    /// owns, and its end reported through the outcome.
    ///
    /// The operation resolves `outcome` — a follow-up's premade one, or a
    /// fresh one.
    ///
    /// `whenEnded` runs at the ending commit, after the VM rests and before the
    /// outcome resolves — so it reads where the operation left the VM, and whoever
    /// awaits the outcome finds its work done.
    @discardableResult
    func launch(
        _ kind: VMNonBringUpKind, origin: VMRequestOrigin = .newWork,
        resolving outcome: VMOutcome = VMOutcome(), whenEnded: WhenEnded? = nil,
        _ body: @escaping @MainActor (borrowing VMOperationContext) async throws -> VMOperationEnding<Void>
    ) throws -> VMOutcome {
        try launchRun(
            .nonBringUp(kind), origin: origin, outcome: outcome, whenEnded: whenEnded, { $0 }, body)
    }

    /// ``launch(_:origin:resolving:whenEnded:_:)`` for a bring-up that starts
    /// no guest — a guest setup.
    @discardableResult
    func launchBringUp(
        _ kind: VMNonStartBringUpKind, identity: VMIdentityOverride = .unavailable,
        whenEnded: WhenEnded? = nil,
        _ body: @escaping @MainActor (borrowing VMBringUpContext) async throws -> VMOperationEnding<Void>
    ) throws -> VMOutcome {
        try launchRun(
            .bringUp(kind.bringUpKind), identity: identity, outcome: VMOutcome(),
            whenEnded: whenEnded,
            { VMBringUpContext(operation: $0) }, body)
    }

    /// ``launch(_:origin:resolving:whenEnded:_:)`` for a guest start, whose
    /// body learns which start it was admitted as from its context.
    @discardableResult
    func launchStartGuest(
        _ kind: VMGuestStartKind, identity: VMIdentityOverride = .unavailable,
        resolving outcome: VMOutcome = VMOutcome(),
        _ body: @escaping @MainActor (borrowing VMGuestStartContext) async throws -> VMOperationEnding<Void>
    ) throws -> VMOutcome {
        try launchRun(
            .bringUp(.guestStart(kind)), identity: identity, outcome: outcome, whenEnded: nil,
            { VMGuestStartContext(bringUp: VMBringUpContext(operation: $0), kind: kind) }, body)
    }

    /// ``launch(_:origin:resolving:whenEnded:_:)`` for a revert to `snapshot`,
    /// resuming the guest at its end when `resumesAfter`.
    @discardableResult
    func launchRevert(
        to snapshot: VMSnapshot, resumesAfter: Bool, origin: VMRequestOrigin = .newWork,
        identity: VMIdentityOverride = .unavailable, resolving outcome: VMOutcome = VMOutcome(),
        _ body: @escaping @MainActor (borrowing VMRevertContext) async throws -> VMOperationEnding<Void>
    ) throws -> VMOutcome {
        try launchRun(
            .bringUp(.reverting(snapshotID: snapshot.id, resumesAfter: resumesAfter)),
            origin: origin, identity: identity, outcome: outcome, whenEnded: nil,
            {
                VMRevertContext(
                    bringUp: VMBringUpContext(operation: $0), snapshot: snapshot,
                    resumesAfter: resumesAfter)
            }, body)
    }

    /// ``launch(_:origin:resolving:whenEnded:_:)`` for a snapshot capture,
    /// whose body learns the mode it was admitted in from its context.
    @discardableResult
    func launchCaptureSnapshot(
        _ mode: VMCaptureMode, resolving outcome: VMOutcome,
        _ body: @escaping @MainActor (borrowing VMCaptureContext) async throws -> VMOperationEnding<Void>
    ) throws -> VMOutcome {
        try launchRun(
            .nonBringUp(.capturingSnapshot(mode)), outcome: outcome, whenEnded: nil,
            { VMCaptureContext(operation: $0, mode: mode) }, body)
    }

    /// ``launch(_:origin:resolving:whenEnded:_:)`` for a clone's copy out of the
    /// bundle in `mode`, whose body learns the mode from its context and
    /// captures with it as a snapshot capture does.
    @discardableResult
    func launchCopyOut(
        _ mode: VMCaptureMode, resolving outcome: VMOutcome = VMOutcome(),
        _ body: @escaping @MainActor (borrowing VMCaptureContext) async throws -> VMOperationEnding<Void>
    ) throws -> VMOutcome {
        try launchRun(
            .nonBringUp(.copyingOut(mode)), outcome: outcome, whenEnded: nil,
            { VMCaptureContext(operation: $0, mode: mode) }, body)
    }

    /// ``launch(_:origin:resolving:whenEnded:_:)`` for the attach of the accessory
    /// `registryID` names — ``attachUSBAccessory(_:_:)`` in a task the
    /// operation owns.
    @discardableResult
    func launchUSBAccessoryAttach(
        _ registryID: UInt64, resolving outcome: VMOutcome,
        _ body: @escaping @MainActor (borrowing VMUSBAttachContext) async throws -> VMOperationEnding<Void>
    ) throws -> VMOutcome {
        try launchRun(
            .nonBringUp(.attachingUSB(registryID: registryID)), outcome: outcome, whenEnded: nil,
            { Self.usbAttachContext(registryID, $0) }, body)
    }

    /// ``run(_:origin:_:_:)`` in a task the operation owns.
    private func launchRun<Context: ~Copyable>(
        _ kind: VMBodyKind, origin: VMRequestOrigin = .newWork,
        identity: VMIdentityOverride = .unavailable, outcome: VMOutcome,
        whenEnded: WhenEnded?,
        _ makeContext: (consuming VMOperationContext) -> Context,
        _ body: @escaping @MainActor (borrowing Context) async throws -> VMOperationEnding<Void>
    ) throws -> VMOutcome {
        let context = makeContext(try admit(kind, origin: origin, identity: identity, outcome: outcome))
        outcome.task = Task { @MainActor in
            let ending: VMOperationEnding<Void>
            do {
                ending = try await body(context)
            } catch {
                ending = .failed(kind.restAfterFailure, error)
            }
            _ = self.finish(ending, outcome: outcome, whenEnded: whenEnded)
        }
        return outcome
    }

    /// ``perform(_:origin:_:)`` for an operation with nothing to await.
    func performNow<T>(
        _ nonBringUp: VMNonBringUpKind,
        _ body: (borrowing VMOperationContext) throws -> VMOperationEnding<T>
    ) throws -> T {
        let kind = VMBodyKind.nonBringUp(nonBringUp)
        let outcome = VMOutcome()
        let context = try admit(kind, origin: .newWork, outcome: outcome)
        let ending: VMOperationEnding<T>
        do {
            ending = try body(context)
        } catch {
            ending = .failed(kind.restAfterFailure, error)
        }
        return try finish(ending, outcome: outcome).get()
    }

    /// Deletes the VM: admits and commits ``VMOperationKind/deleting``, runs
    /// `body` under its context, and moves the VM to
    /// ``VMLifecycle/State/removed`` once the body returns — the only ending
    /// that removes a VM — answering what the body returned.
    ///
    /// A body that throws rests the VM where the kind's
    /// ``VMBodyKind/restAfterFailure`` says.
    func delete<T>(_ body: (borrowing VMOperationContext) async throws -> T) async throws -> T {
        let kind = VMBodyKind.nonBringUp(.deleting)
        let outcome = VMOutcome()
        let context = try admit(kind, origin: .newWork, outcome: outcome)
        let value: T
        do {
            value = try await body(context)
        } catch {
            let ending = VMOperationEnding<T>.failed(kind.restAfterFailure, error)
            return try finish(ending, outcome: outcome).get()
        }
        guard endingOperation(outcome) != nil else { return value }
        if sessionContext != nil { releaseSession() }
        commit { $0.remove() }
        outcome.resolve(.success(()))
        settled(poweredOff: false, sessionEnded: false)
        return value
    }

    /// The one admission step every operation takes, in one synchronous step:
    /// takes the run lock of a VM at rest and re-reads its bundle, settles a
    /// session found to have ended unsettled (``settlement(restoring:)``) —
    /// queueing the baseline revert it owes when `kind` carries the guest's
    /// files forward — decides against what that left, reserves what `kind`
    /// claims beyond this VM, withdraws the restarts owed to the live session
    /// when `kind` ends it (``VMBodyKind/sessionEndRequest``), and
    /// commits — answering the context the committed operation's body acts
    /// with.
    ///
    /// The committed operation resolves `outcome`.
    ///
    /// Throws, committing nothing and letting go of a lock it took unless a
    /// restoration now holds the VM, when the request is refused — as
    /// ``VMAdmission/Refusal/heldByAnotherCopy`` when another copy of Kernova
    /// holds the lock, with what refused a restoration that could not begin,
    /// and as ``VMAwaitsRestoration`` when the request waits out the
    /// restoration holding the VM.
    private func admit(
        _ kind: VMBodyKind, origin: VMRequestOrigin,
        identity: VMIdentityOverride = .unavailable, outcome: VMOutcome
    ) throws -> VMOperationContext {
        let request = VMAdmission.Request.operation(kind.operationKind)
        guard let owner else { throw VMAdmissionRefusal(refusal: .invalidState) }
        let carriesGuestFilesForward = kind.operationKind.carriesGuestFilesForward
        // A continuation of a session that ended carries that session's
        // changes into the one it brings up rather than settling them
        // (``VMFollowUp/Scope/afterSession(_:)``).
        let carries = carriesGuestFilesForward && continuesEndedSession(outcome)
        let tookLock = try takeRunLock(on: owner)
        do {
            try runSettlement(restoring: carriesGuestFilesForward && !carries)
            // The lock attempt just made is read rather than probed again: a
            // hold that ended since would admit a VM this copy does not hold.
            try requireAdmitted(
                request, origin: origin, identity: identity, probingOtherCopies: false)
            try reserve(for: kind.operationKind, on: owner)
        } catch {
            if tookLock, lifecycle.isAtRest { setHold(.none) }
            throw error
        }
        if let request = kind.sessionEndRequest, let live = liveSessionID {
            withdrawContinuations(of: live, .superseded(by: request))
        }
        commitOperation(kind, origin: origin, outcome: outcome, sessionChanges: carries ? .carried : .untouched)
        if carries { lifecycle.owed.removeAll { $0.outcome === outcome } }
        return VMOperationContext(activity: self, kind: kind.operationKind, owner: owner)
    }

    /// Takes the run lock of a VM at rest that holds none, then re-reads its
    /// bundle and where it rests — what another copy may have changed while
    /// this one held nothing — answering whether it took one.
    ///
    /// A lock another copy holds is recorded as ``VMRunLockHold/anotherCopy(_:)``,
    /// which the decision that follows refuses. A VM already holding the lock
    /// — an operation an ending's hook begins — keeps it and re-reads nothing:
    /// no other copy can have written its bundle since.
    private func takeRunLock(on owner: VMInstance) throws -> Bool {
        guard lifecycle.isAtRest, !hold.isThisCopy else { return false }
        let attempt = try owner.bundle.lockRun(watching: otherCopysRelease)
        switch consume attempt {
        case .heldElsewhere(let watch):
            setHold(.anotherCopy(watch))
            return false
        case .taken(let lock):
            setHold(.thisCopy(lock))
        }
        do {
            try owner.bundle.refresh()
        } catch {
            setHold(.none)
            throw error
        }
        reconcileRest()
        return true
    }

    // MARK: - Settling Sessions

    /// The one rule for a session's changes left unsettled
    /// (``VMHostState/hasUnsettledSession``) on a VM this copy holds at rest —
    /// where no session of it is live in any copy: an Ephemeral Mode VM owes
    /// the baseline revert ``onUnsettledSession`` answers, whose landing clears
    /// the marker; any other VM's marker is cleared here.
    ///
    /// Answers the revert owed, unqueued — none unless `restoring`, which
    /// leaves an Ephemeral VM's marker for the next point that restores.
    private func settlement(restoring: Bool) -> [VMFollowUp] {
        guard let owner, lifecycle.isAtRest, hold.isThisCopy, owner.hostState.hasUnsettledSession
        else { return [] }
        guard restoring else {
            if owner.ephemeralBaselineSnapshot == nil { settleUnsettledSession(as: .settlement) }
            return []
        }
        let owed = onUnsettledSession?() ?? []
        if owed.isEmpty { settleUnsettledSession(as: .settlement) }
        return owed
    }

    /// Queues and drains what ``settlement(restoring:)`` answers, throwing
    /// what refused a revert that could not begin.
    private func runSettlement(restoring: Bool) throws {
        let owed = settlement(restoring: restoring)
        guard !owed.isEmpty else { return }
        enqueue(owed)
        drain()
        for restoration in owed {
            if case .failure(let error)? = restoration.outcome.result { throw error }
        }
    }

    /// The one write of ``VMHostState/hasUnsettledSession``, under a permit
    /// for `authority`.
    private func writeUnsettledSession(_ unsettled: Bool, as authority: VMEditPermit.Authority) throws {
        guard let owner else { throw VMAdmissionRefusal(refusal: .invalidState) }
        try VMEditPermit(instance: owner, authority: authority).bundle.commitHostState {
            $0.hasUnsettledSession = unsettled
        }
    }

    /// Clears the marker of a session whose changes are kept as they stand.
    private func settleUnsettledSession(as authority: VMEditPermit.Authority) {
        settleMarker(false, as: authority)
    }

    /// Writes the marker an ending or a settlement leaves, logging a write
    /// that did not land — the marker then stays as it was, and the next point
    /// that reads it settles the session again.
    private func settleMarker(_ unsettled: Bool, as authority: VMEditPermit.Authority) {
        do {
            try writeUnsettledSession(unsettled, as: authority)
        } catch {
            logger.log(
                .error,
                "Could not record how the last session of '\(self.name, privacy: .public)' settled: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Commits the marker before the guest executes, recording what it
    /// replaced for an ending that never sees the guest execute to restore. A
    /// write that fails records nothing.
    fileprivate func markGuestStarting() throws {
        guard let operation = lifecycle.operation, let owner else {
            throw VMAdmissionRefusal(refusal: .invalidState)
        }
        let changes = VMSessionChanges.guestStarting(
            prior: owner.hostState.hasUnsettledSession, before: operation.sessionChanges)
        try writeUnsettledSession(true, as: .operation(operation.kind))
        recordSessionChanges(changes)
    }

    /// Commits the marker before a revert replaces its first file, and records
    /// it; a write that fails records nothing.
    fileprivate func markFilesChanging() throws {
        guard let operation = lifecycle.operation else {
            throw VMAdmissionRefusal(refusal: .invalidState)
        }
        try writeUnsettledSession(true, as: .operation(operation.kind))
        recordSessionChanges(.filesChanging)
    }

    /// The session of the operation with a body holding the VM, once its
    /// guest has executed in it — under its mark, which a session whose guest
    /// executed always holds — or `nil`.
    fileprivate var executedOperationSessionID: UUID? {
        guard case .operating(_, .live(let session, _)) = lifecycle.state else { return nil }
        return session.id
    }

    /// Records the guest of the operation's session executing, as the call
    /// `execution` was minted for just returned
    /// (``VMLifecycle/guestExecuted(_:in:)``).
    fileprivate func recordExecuting(_ execution: borrowing VMGuestExecution, of sessionID: UUID?) {
        commit { $0.guestExecuted(execution, in: sessionID) }
    }

    /// Records the guest of the operation's session paused, as the call
    /// `pause` was minted for just returned
    /// (``VMLifecycle/guestPaused(_:in:)``).
    fileprivate func recordPaused(_ pause: borrowing VMGuestPause, of sessionID: UUID?) {
        commit { $0.guestPaused(pause, in: sessionID) }
    }

    /// Records a revert's files landed over the files it was changing; a
    /// session resumed on them since is what its ending reads instead.
    fileprivate func recordFilesLanded() {
        guard lifecycle.operation?.sessionChanges == .filesChanging else { return }
        recordSessionChanges(.filesLanded)
    }

    /// Records what the operation holding the VM has done to its session's
    /// changes, for its ending to settle.
    fileprivate func recordSessionChanges(_ changes: VMSessionChanges) {
        commit { $0.recordSessionChanges(changes) }
    }

    /// Takes the run lock of a VM at rest that no copy holds and settles a
    /// session it finds ended unsettled — running the baseline revert an
    /// Ephemeral VM owes — then lets the lock go unless that revert now holds
    /// the VM: what the launch does in the step its read adopts the VM, so a
    /// session Kernova died under is settled before anything asks for the VM.
    ///
    /// A VM another copy holds is left as it stands, and recorded held. A
    /// revert that could not begin reports itself, as every follow-up nobody
    /// waits on does.
    func settleUnsettledSessionAtLaunch() {
        guard let owner else { return }
        do {
            guard try takeRunLock(on: owner) else { return }
            defer { if lifecycle.isAtRest { setHold(.none) } }
            try runSettlement(restoring: true)
        } catch {
            logger.log(
                .warning,
                "Could not settle the last session of '\(self.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    // MARK: - Waiting Out Restorations

    /// Runs `attempt`, resolving `outcome`; when it meets a baseline revert it
    /// waits out (``VMAwaitsRestoration``), queues it behind that revert as the
    /// follow-up `waiting` names — run again in the step the revert ends if
    /// it landed, and failing with ``VMRestorationFailed`` otherwise.
    ///
    /// The one way a request waits out its VM's return to the Ephemeral
    /// baseline: the attempt run again is decided afresh in the step the
    /// revert ends, before anything else can be.
    func attemptWaitingOutRestorations(
        _ waiting: VMFollowUp.Waiting, resolving outcome: VMOutcome,
        _ attempt: @escaping @MainActor (VMOutcome) throws -> Void
    ) throws {
        do {
            try attempt(outcome)
        } catch let awaits as VMAwaitsRestoration {
            logger.log(
                .notice,
                "A request on '\(self.name, privacy: .public)' waits for its return to the Ephemeral baseline"
            )
            follow(
                VMFollowUp(
                    scope: .vm, rank: .ordinary, work: .afterRestoration(waiting), request: waiting.request,
                    outcome: outcome
                ) {
                    [weak self] outcome in
                    guard let self else { throw CancellationError() }
                    try self.requireLanded(awaits.restoration)
                    try self.attemptWaitingOutRestorations(waiting, resolving: outcome, attempt)
                })
        }
    }

    /// Throws ``VMRestorationFailed`` unless `restoration` landed.
    private func requireLanded(_ restoration: VMOutcome) throws {
        guard case .failure(let error)? = restoration.result else { return }
        throw VMRestorationFailed(
            vmName: name, baselineName: owner?.ephemeralBaselineSnapshot?.name, underlying: error)
    }

    /// Lets go of the run lock once the VM rests or is removed — the other
    /// half of the rule ``admit(_:origin:identity:outcome:)`` keeps.
    private func releaseRunLockIfAtRest() {
        guard lifecycle.isAtRest || lifecycle.isRemoved, hold.isThisCopy else { return }
        setHold(.none)
        if lifecycle.isAtRest { onRunLockReleased?() }
    }

    /// Records what asking the bundle found about another copy's hold on it —
    /// only for a VM at rest holding no lock, the one case where a holder the
    /// bundle reports can only be another copy.
    ///
    /// A hold the look found may have ended since, so the bundle is asked
    /// again (``probeOtherCopyHold(after:)``), reading nothing on the main
    /// actor.
    func recordOtherCopyHold(heldElsewhere: Bool) {
        guard lifecycle.isAtRest, !hold.isThisCopy else { return }
        if heldElsewhere {
            probeOtherCopyHold(after: .reportedHold)
        } else {
            setHold(.none)
        }
    }

    /// Catches a VM at rest up with whether another copy of Kernova holds its
    /// bundle, and re-reads the bundle only when that copy does — so the VM
    /// claims the identity its bundle carries now.
    ///
    /// A VM at rest that no copy holds claims nothing whatever its bundle
    /// says, so its bundle is read only as the probe reads one it finds let
    /// go.
    func refreshClaim() {
        guard let bundle = probeOtherCopyHold(), hold.isAnotherCopy else { return }
        reread(bundle)
    }

    /// Asks the bundle of a VM at rest holding no lock whether another copy
    /// of Kernova holds it, for an admission, and records the answer: the
    /// bundle it asked, `nil` when it asked none
    /// (``probeOtherCopyHold(after:)``).
    @discardableResult
    func probeOtherCopyHold() -> VMBundle? {
        probeOtherCopyHold(after: .admission)
    }

    /// What a probe of another copy's hold is made for
    /// (``VMActivity/probeOtherCopyHold(after:)``).
    private enum OtherCopyHoldLook {
        /// An admission, which a request waits on and which reads the bundle
        /// on the main actor anyway.
        case admission
        /// A report that another copy held the bundle: a look made earlier,
        /// or that copy letting go of a lock.
        case reportedHold
    }

    /// Asks the bundle of a VM at rest holding no lock whether another copy
    /// of Kernova holds it, for `look`, and records the answer: the bundle it
    /// asked, `nil` when it asked none. A hold found is marked as
    /// ``markOtherCopyHold()`` marks it.
    ///
    /// A mark of another copy's hold ends only in a step that also publishes
    /// a read of the bundle, so nothing sees the VM held by no copy with what
    /// was read before that copy wrote. An admission that finds a marked
    /// bundle free reads it again (``reread(_:)``) and clears the mark in its
    /// own step. Any other look reads nothing on the main actor: one that
    /// finds free a bundle reported held leaves the hold as it is and asks
    /// for a read off the main actor (``onCatchUpOwed``), whose landing clears
    /// the mark with what it read (``catchUp(with:heldElsewhere:takenAt:)``).
    @discardableResult
    private func probeOtherCopyHold(after look: OtherCopyHoldLook) -> VMBundle? {
        guard lifecycle.isAtRest, !hold.isThisCopy, let owner else { return nil }
        let bundle = owner.bundle
        if hold.isAnotherCopy {
            guard !bundle.isRunLockedElsewhere() else { return bundle }
        } else {
            markOtherCopyHold()
            guard !hold.isAnotherCopy, look == .reportedHold else { return bundle }
        }
        switch look {
        case .admission:
            setHold(.none)
            reread(bundle)
        case .reportedHold:
            onCatchUpOwed?()
        }
        return bundle
    }

    /// Asks the bundle of a VM at rest holding no lock, and not marked held,
    /// whether another copy of Kernova holds it — a lock probe, which reads
    /// no file and waits on nothing — marking a hold it finds with the watch
    /// on that copy letting go (``VMBundle/watchOtherCopysHold(_:)``).
    func markOtherCopyHold() {
        guard lifecycle.isAtRest, !hold.isThisCopy, !hold.isAnotherCopy, let owner,
            let watch = owner.bundle.watchOtherCopysHold(otherCopysRelease)
        else { return }
        setHold(.anotherCopy(watch))
    }

    /// What a watch on another copy's hold calls, on any thread, each time a
    /// lock on the bundle is let go: the bundle is asked again on the main
    /// actor (``probeOtherCopyHold(after:)``) while the VM is still marked
    /// held.
    private var otherCopysRelease: @Sendable () -> Void {
        { [weak self] in
            Task { @MainActor in
                guard let self, self.hold.isAnotherCopy else { return }
                self.probeOtherCopyHold(after: .reportedHold)
            }
        }
    }

    /// Re-reads `bundle`'s four state files and where the VM rests.
    private func reread(_ bundle: VMBundle) {
        do throws(UnreadableConfigFile) {
            try bundle.refresh()
        } catch {
            logRereadRefusal(error)
        }
        restAsRead()
    }

    /// What a catch-up read of this VM's bundle that begins now off the main
    /// actor is published against (``catchUp(with:heldElsewhere:takenAt:)``):
    /// `nil` for a VM a catch-up does not re-read — one not at rest, or
    /// holding its run lock, whose bundle no other copy can have written.
    func catchUpTicket() -> VMBundle.ReadTicket? {
        guard lifecycle.isAtRest, !hold.isThisCopy, let owner else { return nil }
        return owner.bundle.readTicket()
    }

    /// Catches a VM at rest up with what another copy of Kernova may have done
    /// while this copy held no lock — `survey`, a read of its bundle begun off
    /// the main actor at `ticket`: whether another copy held the bundle when
    /// the read asked (`heldElsewhere`), the four state files, and where the
    /// VM rests.
    ///
    /// Answers the files the read could not read; `nil`, changing nothing,
    /// when the VM has left rest or taken its run lock, or its bundle has
    /// published a read or a commit, since `ticket`.
    @discardableResult
    func catchUp(
        with survey: VMBundleFiles.Survey, heldElsewhere: Bool, takenAt ticket: VMBundle.ReadTicket
    ) -> [UnreadableConfigFile]? {
        guard lifecycle.isAtRest, !hold.isThisCopy, let owner, owner.bundle.publish(survey, takenAt: ticket)
        else { return nil }
        recordOtherCopyHold(heldElsewhere: heldElsewhere)
        if case .refused(let refusal, _, _) = survey { logRereadRefusal(refusal) }
        restAsRead()
        return owner.bundle.unreadableFiles
    }

    private func logRereadRefusal(_ refusal: UnreadableConfigFile) {
        logger.log(
            .warning,
            "Could not re-read the bundle of '\(self.name, privacy: .public)': \(refusal.localizedDescription, privacy: .public)"
        )
    }

    /// Moves a VM at rest to where its bundle, just re-read, says it rests.
    private func restAsRead() {
        let before = lifecycle.standing
        reconcileRest()
        if lifecycle.standing != before {
            logger.log(
                .notice,
                "Re-read '\(self.name, privacy: .public)' from its bundle: it now rests \(String(describing: self.lifecycle.standing), privacy: .public)"
            )
        }
    }

    /// The one write of ``hold``, noticed by observers of
    /// ``heldByAnotherCopy`` — and logged — when it moves that, so a probe
    /// that finds what the last one found records nothing.
    ///
    /// Finding another copy holding the VM drops the failure it holds
    /// (``VMLifecycle/failure``): what that copy does with the VM is not this
    /// copy's to know, so its record no longer says what the VM's last
    /// attempt was.
    private func setHold(_ new: consuming VMRunLockHold) {
        let wasHeldByAnotherCopy = hold.isAnotherCopy
        hold = new
        guard hold.isAnotherCopy != wasHeldByAnotherCopy else { return }
        if hold.isAnotherCopy {
            logger.log(
                .notice,
                "Found '\(self.name, privacy: .public)' held by another copy of Kernova")
            commit { $0.failure = nil }
        } else {
            logger.log(
                .notice,
                "Another copy of Kernova no longer holds '\(self.name, privacy: .public)'")
        }
        withMutation(keyPath: \.heldByAnotherCopy) {}
    }

    /// The reserve stage, between an operation's admission and its commit and
    /// in the same synchronous step: takes what `kind` claims beyond this VM —
    /// the accessory an attach passes through — so the next decision on any
    /// VM sees the claim. Throws, committing nothing, when the claim is held.
    private func reserve(for kind: VMOperationKind, on owner: VMInstance) throws {
        guard case .attachingUSB(let registryID) = kind else { return }
        guard let accessoryHolders else { throw VMAdmissionRefusal(refusal: .removed) }
        try accessoryHolders.reserve(registryID, for: owner, AccessoryHoldersKey())
    }

    /// The admission commit: the operation holds the VM from here until
    /// ``finish(_:outcome:whenEnded:)``, and resolves `outcome` there.
    private func commitOperation(
        _ kind: VMBodyKind, origin: VMRequestOrigin, outcome: VMOutcome,
        sessionChanges: VMSessionChanges = .untouched
    ) {
        var restoresEphemeralBaseline = false
        if case .bringUp(.reverting(let snapshotID, _)) = kind {
            restoresEphemeralBaseline = owner?.ephemeralBaselineSnapshot?.id == snapshotID
        }
        commit {
            $0.begin(
                kind, origin: origin, outcome: outcome, restoresEphemeralBaseline: restoresEphemeralBaseline,
                sessionChanges: sessionChanges)
        }
    }

    /// The operation holding the VM, which ends here, when `outcome` is its
    /// own.
    private func endingOperation(_ outcome: VMOutcome) -> VMOperation? {
        guard let operation = lifecycle.operation, operation.outcome === outcome else {
            logger.log(
                .fault,
                "Operation on '\(self.name, privacy: .public)' ended while the VM was held by \(self.lifecycle.holdingOperation?.rawValue ?? "nothing", privacy: .public)"
            )
            assertionFailure("An operation ended without holding its VM")
            return nil
        }
        return operation
    }

    /// The one ending commit — the only place a VM leaves an operation to
    /// settle.
    ///
    /// Resolves the outcome for every joined caller, then ends in
    /// ``settled(poweredOff:sessionEnded:)``. An operation that ends on a session a Force
    /// Stop is terminating hands the VM to ``VMOperationKind/forceStopping``
    /// instead, which rests it once that session ends — and the follow-ups
    /// `whenEnded` answers wait for that.
    private func finish<T>(
        _ ending: VMOperationEnding<T>, outcome: VMOutcome, whenEnded: WhenEnded? = nil
    ) -> Result<T, any Error> {
        guard let operation = endingOperation(outcome) else {
            return .failure(VMAdmissionRefusal(refusal: .invalidState))
        }
        // An accessory the operation reserved and never passed through is
        // free again the moment the operation lets go of the VM.
        if let owner { accessoryHolders?.releaseReservations(of: owner, AccessoryHoldersKey()) }
        let result: Result<T, any Error>
        let rest: VMOperationRest
        // The failure the ending records, committed with where it leaves the
        // VM.
        let failure: VMFailure?
        switch ending {
        case .rest(let target, let value):
            rest = target
            result = .success(value)
            failure = nil
        case .failed(let target, let error):
            rest = target
            result = .failure(error)
            failure = operation.kind.recordedFailureVerb.flatMap { owner?.failure(of: $0, endingWith: error) }
        }
        // The one place an operation settles what it did to the session's
        // changes, under its own authority.
        if let marker = operation.sessionChanges.markerAtEnding {
            settleMarker(marker, as: .operation(operation.kind))
        }
        if case .operating(_, .live(let session, .forceStop(let stop))) = lifecycle.state {
            commit {
                $0.state = .forceStopping(session, stop)
                if let failure { $0.failure = failure }
            }
            enqueue(whenEnded?(result.map { _ in () }) ?? [])
            outcome.resolve(result.map { _ in () })
            return result
        }
        let sessionEnd = lifecycle.sessionEnd
        let place = resolve(rest, for: operation)
        // A bring-up that failed before it bound a session — or before its
        // guest executed — still holds the context it opened, with that
        // context's pipes and security scopes.
        if case .rests = place, sessionContext != nil { releaseSession() }
        commit {
            $0.state = .settled(place)
            if let failure { $0.failure = failure }
        }
        if lifecycle.guestIsExecuting { owner?.sessionDidSettleRunning() }
        enqueue(whenEnded?(result.map { _ in () }) ?? [])
        outcome.resolve(result.map { _ in () })
        // A session a complete slot parked has ended settled. A revert's own
        // end settles nothing more: what it leaves is settled by its landing,
        // or retried at the next request, so a failing one cannot queue itself
        // again. Changes carried into a bring-up that ends without the guest
        // executing on them are settled here, as the end they were carried
        // from would have settled them.
        let sessionEnded =
            (sessionEnd != nil || rest == .poweredOff)
            && operation.sessionChanges != .parked && !operation.kind.isRevert
        settled(
            poweredOff: sessionEnd == .poweredOff || rest == .poweredOff,
            sessionEnded: sessionEnded || operation.sessionChanges.holdsCarriedChanges)
        return result
    }

    /// The tail of every step that settles the VM — out of an operation or a
    /// session, or into removal: admits the continuations the sessions that
    /// ended owe (``VMFollowUp/Scope/afterSession(_:)``), then settles a session that
    /// ended (``settlement(restoring:)``) when `sessionEnded` — which a VM a
    /// continuation now holds no longer owes — drains the follow-ups, and lets
    /// go of the run lock unless the VM no longer rests, so an operation the
    /// step admitted, the Ephemeral revert among them, runs under the lock the
    /// ending held.
    private func settled(poweredOff: Bool, sessionEnded: Bool) {
        if poweredOff { owner?.guestDidPowerOff() }
        passEndedSessions()
        if sessionEnded { enqueue(settlement(restoring: true)) }
        drain()
        releaseRunLockIfAtRest()
    }

    /// Where `rest` settles the VM `operation` holds.
    private func resolve(_ rest: VMOperationRest, for operation: VMOperation) -> VMLifecycle.Place {
        switch rest {
        case .live:
            if let session = lifecycle.session { return .live(session) }
            return .rests(self.rest(withoutSlot: .stopped))
        case .atRest(let withoutSlot):
            return .rests(self.rest(withoutSlot: withoutSlot))
        case .asStarted:
            switch operation.admittedFrom {
            case .live: return resolve(.live, for: operation)
            case .rests(.initialBoot): return .rests(self.rest(withoutSlot: .initialBoot))
            case .rests(.stopped), .rests(.suspended), .removed: return .rests(self.rest(withoutSlot: .stopped))
            }
        case .poweredOff:
            return .rests(self.rest(withoutSlot: .stopped))
        }
    }

    // MARK: - Session Actions

    /// Sends a graceful stop through `send` once one is admitted: a settled
    /// live VM, or an operation that tolerates it. `send` is handed the
    /// session the stop was admitted on.
    ///
    /// Takes no admission and moves the VM nowhere — a guest may take minutes to go
    /// down, or never, and the session-ended event is what rests the VM. The
    /// admitted request withdraws the continuations owed to the live session
    /// (``VMFollowUp/Scope/afterSession(_:)``): a stop someone asks for cancels a Restart
    /// waiting on it.
    func requestStop(_ send: (_ session: UUID) async throws -> Void) async throws {
        try requireAdmitted(.sessionAction(.requestStop))
        guard let live = liveSessionID else { throw VMAdmissionRefusal(refusal: .invalidState) }
        withdrawContinuations(of: live, .superseded(by: .stop))
        try await sending(on: live, send)
    }

    /// A Restart's own graceful stop: admitted as ``requestStop(_:)`` is, but
    /// owing `boot` to the end of the live session as its continuation
    /// (``VMFollowUp/Scope/afterSession(_:)``) rather than withdrawing any — so a second
    /// Restart's request, admitted once the first's `send` has returned, joins
    /// the first's end instead of cancelling it.
    func requestStop(
        continuingWith boot: VMFollowUp, _ send: (_ session: UUID) async throws -> Void
    ) async throws {
        try requireAdmitted(.sessionAction(.requestStop))
        guard let live = liveSessionID else { throw VMAdmissionRefusal(refusal: .invalidState) }
        oweBoot(boot, toEndOf: live)
        try await sending(on: live, send)
    }

    /// Owes `boot` to the end of the session `sessionID` names as that
    /// session's continuation (``VMFollowUp/Scope/afterSession(_:)``) —
    /// refused as ``VMAdmission/Refusal/invalidState`` at once when that
    /// session is not live.
    private func oweBoot(_ boot: VMFollowUp, toEndOf sessionID: UUID) {
        enqueue([boot.rescoped(.afterSession(sessionID))])
    }

    /// Runs `send` as session `live`'s stop request in flight
    /// (``VMLifecycle/Session/stopRequestInFlight``), so admission refuses a
    /// second one on that session meanwhile
    /// (``VMAdmission/Refusal/stopRequestInFlight``). The mark is the
    /// session's own, so one still returning from a session that has ended
    /// leaves the next session alone.
    private func sending(on live: UUID, _ send: (_ session: UUID) async throws -> Void) async throws {
        markStopRequest(true, on: live)
        defer { markStopRequest(false, on: live) }
        try await send(live)
    }

    /// Marks whether a graceful stop request is being sent to session
    /// `sessionID`, while that session is the one in memory.
    private func markStopRequest(_ inFlight: Bool, on sessionID: UUID) {
        lifecycle.markStopRequest(inFlight, on: sessionID)
    }

    /// Force Stop: marks the live session *stopping* at admission — on a
    /// settled live VM by committing ``VMOperationKind/forceStopping``, during
    /// an operation that tolerates it on that operation's session — then
    /// sends the stop through `send`, answering the outcome every caller of
    /// it awaits. A second Force Stop joins the first: it answers that
    /// outcome and sends nothing.
    ///
    /// The outcome resolves when the session ends — the stop's completion, or
    /// Virtualization ending the session some other way first — or with the
    /// stop's error, which leaves the session live. No task waits on the
    /// stop's completion itself, so none outlives the session. An operation
    /// that tolerated the stop keeps holding the VM until its body ends.
    ///
    /// The admission — or the join of a Force Stop already under way —
    /// withdraws the continuations owed to the session
    /// (``VMFollowUp/Scope/afterSession(_:)``), so the session's end settles as an end no
    /// Restart is owed does.
    func forceStop(_ send: () throws -> Void) throws -> VMOutcome {
        try forceStop(continuingWith: nil, send)
    }

    /// Force Restart's own Force Stop: admitted as ``forceStop(_:)`` is, but
    /// owing `boot` to the end of the session it terminates as its
    /// continuation (``VMFollowUp/Scope/afterSession(_:)``) rather than withdrawing any —
    /// so a Restart already waiting on that session restarts with it, as a
    /// second Restart's graceful stop joins the first's
    /// (``requestStop(continuingWith:_:)``).
    func forceStop(continuingWith boot: VMFollowUp, _ send: () throws -> Void) throws -> VMOutcome {
        try forceStop(continuingWith: Optional(boot), send)
    }

    private func forceStop(continuingWith boot: VMFollowUp?, _ send: () throws -> Void) throws -> VMOutcome {
        let stop = VMOutcome()
        let sessionID: UUID
        switch decide(.sessionAction(.forceStop), posture: .commit) {
        case .join(let outcome):
            // The Force Stop already under way ends the session this one
            // would have: a Force Restart's boot is owed to that end, and a
            // Force Stop someone asks for cancels a Force Restart's.
            if let live = liveSessionID {
                if let boot {
                    oweBoot(boot, toEndOf: live)
                } else {
                    withdrawContinuations(of: live, .superseded(by: .stop))
                }
            } else if let boot {
                boot.outcome.resolve(.failure(followUpRefusal(.invalidState, for: boot)))
            }
            return outcome
        case .refuse(let reason):
            throw VMAdmissionRefusal(refusal: reason)
        case .wait:
            // Only a request carrying the guest's files forward waits.
            throw VMAdmissionRefusal(refusal: .invalidState)
        case .admit:
            // Admitted only on a settled live VM, or on the live session of an
            // operation that tolerates the stop.
            guard let session = lifecycle.session else {
                throw VMAdmissionRefusal(refusal: .invalidState)
            }
            sessionID = session.id
            commit { $0.forceStop(stop) }
            if let boot {
                oweBoot(boot, toEndOf: sessionID)
            } else {
                withdrawContinuations(of: sessionID, .superseded(by: .stop))
            }
        }
        do {
            try send()
        } catch {
            forceStopFailed(on: sessionID, error)
        }
        return stop
    }

    /// The outcome of the Force Stop terminating the live session, while one
    /// is in flight.
    var pendingForceStop: VMOutcome? { lifecycle.pendingForceStop }

    /// Whether a stop has been sent to the live session — a Force Stop, or the
    /// operation's own — and the session has not ended.
    var liveSessionIsStopping: Bool { lifecycle.pendingStop != nil }

    /// The Force Stop terminating session `sessionID` failed with `error`: the
    /// session is live and no longer stopping, and every caller of the stop is
    /// handed the error. A ``VMOperationKind/forceStopping`` holding the
    /// session ends back where it started.
    private func forceStopFailed(on sessionID: UUID, _ error: any Error) {
        guard lifecycle.session?.id == sessionID, let stop = lifecycle.pendingForceStop else { return }
        logger.log(
            .error,
            "Failed to force-stop VM '\(self.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
        )
        switch lifecycle.state {
        case .forceStopping:
            _ = finish(VMOperationEnding<Void>.failed(.asStarted, error), outcome: stop)
        case .operating:
            commit { $0.setOperationStop(nil) }
            stop.resolve(.failure(error))
        case .settled, .removed:
            break
        }
    }

    /// Cancels the operation of `family` holding the VM, whose own task
    /// unwinds it.
    func cancel(_ family: VMOperationKind.Family) throws {
        try requireAdmitted(.cancel(family))
        lifecycle.operation?.outcome.task?.cancel()
    }

    /// Evicts a VM at rest from the library: it admits nothing afterwards.
    func remove() throws {
        try requireAdmitted(.evict)
        commit { $0.remove() }
        settled(poweredOff: false, sessionEnded: false)
    }

    /// Re-derives where a VM at rest rests from its bundle as it stands
    /// (``VMLifecycle/Rest/derived(for:layout:)``); the failure it holds
    /// stays beside whatever rest that is.
    func reconcileRest() {
        guard let owner, case .settled(.rests(let rest)) = lifecycle.state else { return }
        let derived = VMLifecycle.Rest.derived(for: owner.configuration, layout: owner.bundleLayout)
        guard derived != rest else { return }
        commit { $0.state = .settled(.rests(derived)) }
    }

    #if DEBUG
    /// Puts the VM straight where `placed` is, under what holds it and with
    /// the failure it holds, bypassing every rule a transition obeys — the run
    /// lock's among them, which it neither takes nor releases; tests only, and
    /// the one way a test places a VM. What the VM is owed is kept. Only an operation's own ending may
    /// move the VM out of it, so a test awaits the outcome of an operation
    /// whose body is running before placing a VM.
    ///
    /// The run lock follows the placement as an operation's admission and
    /// ending move it — held while the VM is neither at rest nor removed — and
    /// a placement holding a session is left as the bring-up that began it
    /// leaves one: its changes unsettled (``VMHostState/hasUnsettledSession``).
    /// A bundle another copy holds is left to that copy.
    func placeForTesting(_ placed: VMLifecycle) {
        commit {
            $0.state = placed.state
            $0.failure = placed.failure
        }
        if placed.isAtRest || placed.isRemoved {
            if hold.isThisCopy { setHold(.none) }
        } else {
            takeRunLockForTesting()
            if placed.sessionID != nil, hold.isThisCopy {
                do {
                    try writeUnsettledSession(
                        true, as: .operation(.bringUp(.guestStart(.starting(recovery: false)))))
                } catch {
                    preconditionFailure("A placed session could not be marked unsettled: \(error)")
                }
            }
        }
        drain()
    }

    /// Takes the VM's run lock as an operation's admission would, unless this
    /// or another copy holds it — for a fixture built where a VM holds one.
    func takeRunLockForTesting() {
        guard !hold.isThisCopy, let owner else { return }
        do {
            let attempt = try owner.bundle.lockRun(watching: otherCopysRelease)
            switch consume attempt {
            case .heldElsewhere(let watch): setHold(.anotherCopy(watch))
            case .taken(let lock): setHold(.thisCopy(lock))
            }
        } catch {
            preconditionFailure("A fixture's run lock could not be taken: \(error)")
        }
    }
    #endif

    /// The one write of where the VM is and what holds it after
    /// construction, so every edge of a session's guest is noticed wherever
    /// the transition came from — its pause starting and ending, its beginning
    /// to run, and a session's first execution, which is when its guest first
    /// executes and whose follow-ups are queued for the step's drain. A
    /// mutation that leaves the lifecycle as it was commits nothing.
    ///
    /// What the VM is owed, and a stop request's send, are written apart: no
    /// edge reads them, and neither moves the VM.
    private func commit(_ mutate: (inout VMLifecycle) -> Void) {
        let before = lifecycle
        var after = lifecycle
        mutate(&after)
        guard after != before else { return }
        lifecycle = after
        stateCommits &+= 1
        if before.guestIsPaused != lifecycle.guestIsPaused { owner?.guestPauseDidChange(lifecycle.guestIsPaused) }
        guard let session = lifecycle.session else { return }
        let sameSession = before.session?.id == session.id
        if lifecycle.guestRuns, !sameSession || !before.guestRuns { owner?.guestBeganRunning() }
        if !sameSession, session.guest == .executing { enqueue(onSessionStarted?() ?? []) }
    }

    // MARK: - Session Events

    /// Builds the event sink a new session delivers into.
    ///
    /// Events hop to the main actor and apply only while the delivering
    /// session is still the one this instance holds.
    func makeSessionEvents() -> VMSessionEvents {
        VMSessionEvents { [weak self] sessionID, event in
            Task { @MainActor in
                self?.deliverSessionEvent(event, from: sessionID)
            }
        }
    }

    /// Applies `event` if `sessionID` still names the live session; drops it
    /// otherwise.
    func deliverSessionEvent(_ event: VMSessionEvent, from sessionID: UUID) {
        guard liveSessionID == sessionID else { return }
        handleSessionEvent(event)
    }

    func handleSessionEvent(_ event: VMSessionEvent) {
        switch event {
        case .guestDidStop:
            if let sessionID = liveSessionID { sessionEnded(.poweredOff, from: sessionID) }
            logger.log(.notice, "Guest stopped for VM '\(self.name, privacy: .public)'")
        case .didStopWithError(let error):
            // An end a stop was pending on is the end that stop asked for
            // (``sessionEnded(_:from:)``), so its error is no failure.
            logger.log(
                liveSessionIsStopping ? .notice : .error,
                "VM '\(self.name, privacy: .public)' stopped with error: \(error.localizedDescription, privacy: .public)"
            )
            if let sessionID = liveSessionID {
                sessionEnded(.stoppedWithError(message: error.localizedDescription), from: sessionID)
            }
        case .stopDidComplete:
            // A completed stop leaves nothing live: the session ends here,
            // the way its stop asked (``sessionEnded(_:from:)``).
            if let sessionID = liveSessionID { sessionEnded(.poweredOff, from: sessionID) }
        case .stopDidFail(let error):
            guard let sessionID = liveSessionID else { break }
            if let stop = takeOperationStop(of: sessionID) {
                stop.resolve(.failure(error))
            } else {
                forceStopFailed(on: sessionID, error)
            }
        case .networkAttachmentDisconnected(let error):
            sessionContext?.networkAttachmentCoordinator?.attachmentWasDisconnected(error: error)
        case .usbPassthroughDeviceDidDisconnect(let deviceID):
            // VZ has already detached the device; only Kernova's record of it
            // is left to drop. An unplug is routine — a fast user switch
            // disconnects every assigned accessory too — so it never alerts.
            guard let gone = accessoryLeftGuest(deviceID: deviceID) else { break }
            logger.log(
                .notice,
                "USB accessory \(gone.accessory.displayName, privacy: .public) disconnected from VM '\(self.name, privacy: .public)'"
            )
        }
    }

    /// The one session-ended path: the session `sessionID` ended, whatever
    /// holds it. A settled VM rests; a ``VMOperationKind/forceStopping`` ends
    /// with it; any other operation keeps holding the VM and learns its
    /// session is gone. Dropped when the session is no longer the one in
    /// memory.
    ///
    /// A session a stop is pending on ended the way that stop asked,
    /// whichever callback reported its end — the stop's completion, or
    /// `didStopWithError` from ending its process outside Kernova, as the
    /// pending stop's instruction tells the user to: powered off for a Force
    /// Stop, and ended by the operation for the operation's own stop.
    private func sessionEnded(_ reported: VMSessionEnd, from sessionID: UUID) {
        guard liveSessionID == sessionID else { return }
        let pending = lifecycle.pendingStop
        let end: VMSessionEnd =
            switch pending {
            case .forceStop: .poweredOff
            case .byOperation: .endedByOperation
            case nil: reported
            }
        if pending?.forceStopOutcome != nil {
            logger.log(.notice, "Force-stopped VM '\(self.name, privacy: .public)'")
        }
        switch lifecycle.state {
        case .forceStopping(_, let stop):
            releaseSession()
            _ = finish(VMOperationEnding<Void>.rest(.poweredOff, ()), outcome: stop)
        case .operating:
            endOperationSession(end)
        case .settled:
            releaseSession()
            commit { $0.settledSessionEnded(end, resting: rest(withoutSlot: .stopped)) }
            settled(poweredOff: end == .poweredOff, sessionEnded: true)
        case .removed:
            return
        }
        guard case .stoppedWithError(let message) = end else { return }
        onSessionStoppedWithError?(message)
    }

    /// Marks the session of the operation with a body holding the VM ended
    /// the way `end` says, keeping the operation, and answers the stop that
    /// was pending on it — a Force Stop, or the operation's own
    /// (``stopOperationSession(_:)``): the session it was meant to end has
    /// ended.
    private func endOperationSession(_ end: VMSessionEnd) {
        let stop = lifecycle.pendingStop
        releaseSession()
        commit { $0.endSession(end) }
        stop?.outcome.resolve(.success(()))
    }

    /// Releases the session context, if one is open, every accessory the
    /// session held, and every follow-up scoped to it.
    private func releaseSession() {
        let ended = sessionContext
        ended?.tearDown()
        sessionContext = nil
        dropSessionFollowUps()
        guard let owner else { return }
        accessoryHolders?.releaseAll(of: owner, AccessoryHoldersKey())
        if let ended { owner.sessionDidEnd(ended) }
    }

    // MARK: - USB Accessories

    /// The library's record of which VM holds each accessory; `nil` for a VM
    /// no library holds, which holds none.
    private var accessoryHolders: VMAccessoryHolders? { owner?.peers?.accessoryHolders }

    /// Drops the attachment `deviceID` names from what this VM's guest holds,
    /// answering it — an unplug VZ reported, or one the host's own evidence
    /// shows. `nil` when the guest held no such attachment.
    @discardableResult
    func accessoryLeftGuest(deviceID: UUID) -> AttachedUSBAccessory? {
        guard let owner else { return nil }
        return accessoryHolders?.release(deviceID: deviceID, of: owner, AccessoryHoldersKey())
    }

    /// Spends the return owed to this VM of the accessory carrying `identity`,
    /// answering the session it is owed to — `nil` when none is owed here.
    func spendOwedReturn(of identity: USBAccessoryIdentity) -> UUID? {
        guard let owner,
            accessoryHolders?.spendOwedReturn(of: identity, to: owner, AccessoryHoldersKey()) == true
        else { return nil }
        return liveSessionID
    }

    // MARK: - Session Lifecycle

    /// Whether a bring-up has opened a session on this VM since the library
    /// built it (``beginSessionContext(_:_:)``), however that session ended —
    /// what the launch pass passes a VM over by
    /// (``VMCommandCore/startVMsMarkedToStartAutomatically(_:)``), so it never
    /// starts one somebody has already started here.
    @ObservationIgnored private(set) var hasBegunSession = false

    // swiffery:ignore:parameters bringUp - an access token: its type admits the caller
    /// Installs the context `make` opens as the session context of the
    /// bring-up holding the VM, ending whatever attempt that bring-up had open
    /// first — so an attempt's pipes and security scopes are always released
    /// before the next attempt's are taken — and answers the attempt the
    /// configuration build fills and the session is bound to.
    func beginSessionContext(
        _ bringUp: borrowing VMBringUpContext, _ make: () -> VMSessionContext
    ) -> VMSessionAttempt {
        endOperationSessionItself()
        let context = make()
        sessionContext = context
        hasBegunSession = true
        return VMSessionAttempt(context: context)
    }

    #if DEBUG
    /// Installs the context `make` opens with no bring-up behind it, releasing
    /// any prior one; tests only.
    @discardableResult
    func installSessionContextForTesting(_ make: () -> VMSessionContext) -> VMSessionContext {
        sessionContext?.tearDown()
        let context = make()
        sessionContext = context
        return context
    }
    #endif

    /// Takes the pipes, cold-attached removable media and directory share a
    /// configuration build produced into `attempt`'s session context.
    func adoptBuildProducts(_ attempt: borrowing VMSessionAttempt, _ result: VMSessionBuildProducts) {
        let context = attempt.context
        context.serialInputPipe = result.serialInputPipe
        context.serialOutputPipe = result.serialOutputPipe
        context.liveRemovableMedia = result.coldRemovableMedia
        context.directoryShare = result.directoryShare
        context.vmnetNetworks = result.vmnetNetworks
    }

    /// Stores `session`, which the engine just made delivering into
    /// ``makeSessionEvents()``, in `attempt`'s session context, and binds it to
    /// the bring-up that holds the VM, answering that context.
    func beginSession(
        _ attempt: consuming VMSessionAttempt, _ session: any VMSessionOperating
    ) -> VMSessionContext {
        let context = attempt.context
        context.session = session
        commit { $0.bind(session.id) }
        return context
    }

    #if DEBUG
    /// Binds a session identity with no `VZVirtualMachine` behind it to the
    /// bring-up holding the VM — what ``VMBringUpContext/bindSessionForTesting(_:)``
    /// does.
    fileprivate func bindSession(withoutMachine sessionID: UUID) {
        commit { $0.bind(sessionID) }
    }
    #endif

    // MARK: - Context Reads

    /// The session in memory of the operation with a body holding the VM.
    fileprivate var operationSessionID: UUID? {
        guard case .operating = lifecycle.state else { return nil }
        return lifecycle.sessionID
    }

    // swiffery:ignore:parameters bringUp - an access token: its type admits the caller
    /// Sends the bring-up's session a stop, marked on the session
    /// (``VMSessionStop/byOperation(_:)``), and waits for it to answer:
    /// returns once the session has ended — the stop completed, or the
    /// session ended some other way first — and throws the stop's error,
    /// the session still in memory. Returns at once when the bring-up holds no
    /// session, whether or not its guest has executed.
    ///
    /// No other stop can be pending: a bring-up tolerates no session action
    /// (``VMOperationKind/declaration``), and its body awaits this one.
    fileprivate func stopOperationSession(_ bringUp: borrowing VMBringUpContext) async throws {
        guard operationSessionID != nil, let session else { return }
        let stop = VMOutcome()
        commit { $0.setOperationStop(.byOperation(stop)) }
        session.stop()
        try await stop.value()
    }

    /// Clears the operation's own stop of session `sessionID`, answering the
    /// outcome its body awaits — `nil` when none is pending.
    private func takeOperationStop(of sessionID: UUID) -> VMOutcome? {
        guard operationSessionID == sessionID, case .byOperation(let stop)? = lifecycle.pendingStop else { return nil }
        commit { $0.setOperationStop(nil) }
        return stop
    }

    /// Ends the operation's session — before or after its guest executed — or,
    /// before a bring-up bound one, releases the context it opened.
    fileprivate func endOperationSessionItself() {
        if operationSessionID != nil {
            endOperationSession(.endedByOperation)
        } else if sessionContext != nil {
            releaseSession()
        }
    }
}

// MARK: - Run Lock

/// Whose copy of Kernova holds a VM's bundle run lock, as that VM's
/// ``VMActivity`` last learned it.
///
/// A hold another copy takes is learned only by the next look, and its end
/// as it comes, through the watch the hold carries.
enum VMRunLockHold: ~Copyable {
    /// No copy, as far as this one knows.
    case none
    /// This copy, holding the lock itself.
    case thisCopy(VMBundleRunLock)
    /// Another copy, as this copy's last lock attempt or probe found, watched
    /// for letting go since before that look.
    case anotherCopy(VMBundleRunLockWatch)

    var isThisCopy: Bool {
        switch self {
        case .thisCopy: true
        case .none: false
        case .anotherCopy: false
        }
    }

    var isAnotherCopy: Bool {
        switch self {
        case .anotherCopy: true
        case .none: false
        case .thisCopy: false
        }
    }
}

// MARK: - Contexts

/// The authority an operation's body acts with, minted only by ``VMActivity``
/// for the operation holding the VM.
///
/// Non-copyable and passed to the body borrowed, so the body cannot store it,
/// capture it in a task, or use it after its operation ended.
package struct VMOperationContext: ~Copyable, Sendable {
    private let activity: VMActivity
    let kind: VMOperationKind

    /// The machine-file operations on the bundle of the VM this operation
    /// holds — the only way to reach them.
    package let bundle: VMBundle.MachineFiles

    /// The permit the operation's own writes to the VM's state files act
    /// with.
    package let permit: VMEditPermit

    /// What ``VMBundle/MachineFiles/init(of:_:)`` asks for, so only a context
    /// can reach a VM's machine files: the initializer is `fileprivate`, which
    /// `@testable import` does not open.
    struct MachineFilesKey {
        fileprivate init() {}
    }

    /// `owner` is a reference the caller owns: given a copy of a borrowed one,
    /// the Swift 6.4 optimizer leaks that copy in `SILCombine` and the `-O`
    /// build crashes (https://github.com/swiftlang/swift/issues/93409).
    @MainActor
    fileprivate init(activity: VMActivity, kind: VMOperationKind, owner: VMInstance) {
        self.activity = activity
        self.kind = kind
        self.bundle = VMBundle.MachineFiles(of: owner, MachineFilesKey())
        self.permit = VMEditPermit(instance: owner, authority: .operation(kind))
    }

    /// The VM this operation holds.
    package var instance: VMInstance { permit.instance }

    /// The operation's live session, or `nil` once it ended or before a
    /// bring-up created one.
    @MainActor package var session: (any VMSessionOperating)? {
        activity.operationSessionID == nil ? nil : activity.session
    }

    /// The identity of the operation's live session, or `nil`.
    @MainActor package var sessionID: UUID? { activity.operationSessionID }

    /// Ends the operation's session itself — a save, a revert — keeping the
    /// operation; before a bring-up has bound a session, releases the context
    /// it opened.
    @MainActor package func endSession() {
        activity.endOperationSessionItself()
    }

    /// Runs `execute` — the call that first has the guest execute: a boot's
    /// start, a restored session's resume — handing it the
    /// ``VMGuestExecution`` that call takes, minted only once the session's
    /// changes are committed as unsettled, and recording the guest as executed
    /// — and executing — once it returns.
    ///
    /// A mark that cannot be written throws before `execute` runs, and a mark
    /// `execute` threw after is retracted at the operation's ending, back to
    /// the value it replaced — so a bring-up that fails before the guest
    /// executes leaves the marker as it found it.
    ///
    /// The guest executes only on a bundle holding no suspend slot: the slot is
    /// set aside before `execute` runs — a spend that cannot be made throws
    /// first, as does a resume from the slot that finds none to spend — put
    /// back when `execute` throws, and removed once it returns.
    @MainActor package func executingGuest<T>(
        _ execute: @MainActor (borrowing VMGuestExecution) async throws -> T
    ) async throws -> T {
        try await runningGuest(execute, recordsExecution: true)
    }

    /// ``executingGuest(_:)`` for the macOS installer's run, `install`, which
    /// has the guest execute while it runs and returns only once the install
    /// has ended — reporting the install, not the guest. The session's
    /// changes are marked and settled as a guest's run, and the guest is never
    /// recorded executing: its session stays one whose guest no call has
    /// reported, until it ends.
    @MainActor package func installingGuest<T>(
        _ install: @MainActor (borrowing VMGuestExecution) async throws -> T
    ) async throws -> T {
        try await runningGuest(install, recordsExecution: false)
    }

    /// ``executingGuest(_:)``, recording the guest executing once `execute`
    /// returns when `recordsExecution`.
    @MainActor private func runningGuest<T>(
        _ execute: @MainActor (borrowing VMGuestExecution) async throws -> T, recordsExecution: Bool
    ) async throws -> T {
        try activity.markGuestStarting()
        let spent = try bundle.spendSaveFile()
        // A resume that finds no slot to spend has lost track of the one it
        // loaded: a bundle Finder moved before the library followed it took the
        // slot along, where it would outlive the guest run past it.
        guard spent || !kind.resumesFromSaveFile else { throw VirtualizationError.noSaveFile }
        let execution = VMGuestExecution()
        let value: T
        do {
            value = try await execute(execution)
        } catch {
            if spent { bundle.reinstateSpentSaveFile() }
            throw error
        }
        activity.recordSessionChanges(.guestExecuted)
        if spent { bundle.removeSpentSaveFile() }
        if recordsExecution { activity.recordExecuting(execution, of: nil) }
        return value
    }

    /// Pauses the operation's guest through `session`, recording it paused
    /// once the pause returns — the one way a body pauses a guest.
    @MainActor package func pauseGuest(_ session: any VMSnapshotSessionOperating) async throws {
        let sessionID = activity.operationSessionID
        let pause = VMGuestPause()
        try await session.pause(pause)
        activity.recordPaused(pause, of: sessionID)
    }

    /// Pauses the operation's guest through `session` when Virtualization
    /// reports it running, recording it paused once a pause returns.
    @MainActor package func pauseGuestIfRunning(_ session: any VMSnapshotSessionOperating) async throws {
        let sessionID = activity.operationSessionID
        let pause = VMGuestPause()
        guard try await session.pauseIfRunning(pause) else { return }
        activity.recordPaused(pause, of: sessionID)
    }

    /// Resumes the operation's guest through `session` — a hot resume —
    /// recording it executing once the resume returns. Refused once that
    /// session is gone, or before a bring-up's own guest has executed, whose
    /// first execution is ``executingGuest(_:)``'s.
    @MainActor package func resumeGuest(_ session: any VMSnapshotSessionOperating) async throws {
        guard let sessionID = activity.executedOperationSessionID else {
            throw VMAdmissionRefusal(refusal: .invalidState)
        }
        let execution = VMGuestExecution()
        try await session.resume(execution)
        activity.recordExecuting(execution, of: sessionID)
    }

    /// Resumes the operation's guest through `session` when Virtualization
    /// reports it paused — a write of its state handing back a guest it paused —
    /// recording it executing once a resume returns. Refused as
    /// ``resumeGuest(_:)`` is.
    @MainActor package func resumeGuestIfPaused(_ session: any VMSnapshotSessionOperating) async throws {
        guard let sessionID = activity.executedOperationSessionID else {
            throw VMAdmissionRefusal(refusal: .invalidState)
        }
        let execution = VMGuestExecution()
        guard try await session.resumeIfPaused(execution) else { return }
        activity.recordExecuting(execution, of: sessionID)
    }

    /// Commits the session's changes as unsettled before a revert replaces its
    /// first file, so a revert cut short is owed again; a write that fails
    /// throws, replacing nothing.
    @MainActor package func changingFiles() throws {
        try activity.markFilesChanging()
    }

    /// Records that a revert's files have all landed, which settles the
    /// session at the operation's ending — unless a session has resumed on
    /// them since, whose own end settles them.
    @MainActor package func filesLanded() {
        activity.recordFilesLanded()
    }

    /// Records that a complete suspend slot now holds the session, which
    /// settles it at the operation's ending.
    @MainActor package func parkedSession() {
        activity.recordSessionChanges(.parked)
    }

    /// Drops the attachment `deviceID` names from what this VM's guest
    /// holds, answering it — `nil` when the guest held no such attachment.
    @MainActor @discardableResult
    package func releaseAccessory(deviceID: UUID) -> AttachedUSBAccessory? {
        activity.accessoryLeftGuest(deviceID: deviceID)
    }

    // swiffery:ignore:parameters grant - an access token: its type admits the caller
    /// Takes `item` off the operation's guest through `detach`, so the guest's
    /// state can be written, and owes it back to that guest: its next arrival
    /// goes there, unless nothing durable identifies it.
    ///
    /// Owed from just before `detach`, because macOS can assign the accessory
    /// back before that returns, and forgiven when `detach` throws, which
    /// leaves the guest holding `item`. The session's end drops what is still
    /// owed, so a suspend that parks its session owes nothing.
    @MainActor func takeAccessoryOff(
        _ item: AttachedUSBAccessory, _ grant: VMLiveStateCapture.SaveGrant,
        _ detach: () async throws -> Void
    ) async throws {
        let holders = instance.peers?.accessoryHolders
        holders?.oweReturn(of: item, to: instance, AccessoryHoldersKey())
        do { try await detach() } catch {
            if let identity = item.accessory.identity {
                holders?.spendOwedReturn(of: identity, to: instance, AccessoryHoldersKey())
            }
            throw error
        }
        releaseAccessory(deviceID: item.deviceID)
    }
}

/// The authority an accessory attach's body acts with: an operation admitted
/// to attach `reservation`'s accessory, whose admission reserved it — minted
/// only by ``VMActivity/attachUSBAccessory(_:_:)``.
struct VMUSBAttachContext: ~Copyable, Sendable {
    let operation: VMOperationContext
    let reservation: VMAccessoryReservation

    fileprivate init(
        operation: consuming VMOperationContext, reservation: consuming VMAccessoryReservation
    ) {
        self.operation = operation
        self.reservation = reservation
    }
}

/// One accessory reserved for one VM in the library's
/// ``VMAccessoryHolders`` — what ``USBAccessoryProviding/attach(_:)`` takes,
/// so no accessory is passed through to a guest unless it is reserved for
/// that guest's VM.
///
/// Minted only by an attach's admission, once the reservation is written.
/// Non-copyable and passed borrowed, so it cannot outlive the operation that
/// reserved it.
package struct VMAccessoryReservation: ~Copyable, Sendable {
    package let registryID: UInt64
    /// The VM the accessory is reserved for.
    package let instance: VMInstance

    fileprivate init(registryID: UInt64, instance: VMInstance) {
        self.registryID = registryID
        self.instance = instance
    }

    /// Records `attached` as the guest's, answering whether the reservation
    /// still stood — `false` once the VM's session ended under the attach,
    /// which released it.
    @MainActor func hold(_ attached: AttachedUSBAccessory) -> Bool {
        instance.peers?.accessoryHolders.settle(
            registryID, as: attached, for: instance, AccessoryHoldersKey()) ?? false
    }
}

/// What every write to ``VMAccessoryHolders`` asks for, so only this file —
/// ``VMActivity``'s admission, operation endings, session teardown and
/// unplugs, and the reservations it mints — writes the holder map. The
/// initializer is `fileprivate`, which `@testable import` does not open.
struct AccessoryHoldersKey {
    fileprivate init() {}
}

/// The authority a bring-up's body acts with — the only one
/// ``VMActivity/beginSessionContext(_:_:)`` takes, so only a bring-up,
/// admitted past the identity check, opens a session attempt
/// (``VMSessionAttempt``) to fill and bind a session to.
package struct VMBringUpContext: ~Copyable, Sendable {
    package let operation: VMOperationContext

    fileprivate init(operation: consuming VMOperationContext) {
        self.operation = operation
    }

    /// Stops the bring-up's session — a revert's teardown, the installer's VM
    /// — returning once the session has ended, by the stop's completion or
    /// Virtualization ending it some other way first, and throwing the stop's
    /// error with the session still in memory, which
    /// ``VMOperationContext/endSession()`` then ends. With no session there is
    /// nothing to stop.
    @MainActor package func stopSession() async throws {
        try await operation.activityForBringUp.stopOperationSession(self)
    }

    #if DEBUG
    /// Binds a session identity with no `VZVirtualMachine` behind it; tests
    /// only.
    @MainActor func bindSessionForTesting(_ sessionID: UUID) {
        operation.activityForTesting.bindSession(withoutMachine: sessionID)
    }
    #endif
}

/// One boot attempt's open session context: what
/// ``VMActivity/beginSessionContext(_:_:)`` answers once it has ended the
/// bring-up's attempt before it, the configuration build's products go into
/// (``VMActivity/adoptBuildProducts(_:_:)``), and the session is bound through
/// (``VMActivity/beginSession(_:_:)``), which consumes it: no session is bound
/// to a bring-up but through a context opened for it after the one before it
/// ended.
package struct VMSessionAttempt: ~Copyable, Sendable {
    let context: VMSessionContext

    fileprivate init(context: VMSessionContext) {
        self.context = context
    }
}

/// The authority a guest start's body acts with: a bring-up admitted as
/// `kind`, minted only by ``VMActivity/launchStartGuest(_:identity:resolving:_:)``.
package struct VMGuestStartContext: ~Copyable, Sendable {
    package let bringUp: VMBringUpContext
    package let kind: VMGuestStartKind

    fileprivate init(bringUp: consuming VMBringUpContext, kind: VMGuestStartKind) {
        self.bringUp = bringUp
        self.kind = kind
    }
}

/// The authority a capture's body acts with: a snapshot capture or a clone's
/// copy admitted in `mode`, minted only by
/// ``VMActivity/launchCaptureSnapshot(_:resolving:_:)`` and
/// ``VMActivity/launchCopyOut(_:resolving:_:)``.
package struct VMCaptureContext: ~Copyable, Sendable {
    package let operation: VMOperationContext
    package let mode: VMCaptureMode

    fileprivate init(operation: consuming VMOperationContext, mode: VMCaptureMode) {
        self.operation = operation
        self.mode = mode
    }
}

/// The authority a revert's body acts with: a bring-up admitted to revert to
/// `snapshot`, minted only by ``VMActivity/launchRevert(to:resumesAfter:origin:identity:resolving:_:)``.
package struct VMRevertContext: ~Copyable, Sendable {
    package let bringUp: VMBringUpContext
    package let snapshot: VMSnapshot
    /// Whether the revert brings the guest back up on the snapshot's saved
    /// state once the files are in place.
    package let resumesAfter: Bool

    fileprivate init(bringUp: consuming VMBringUpContext, snapshot: VMSnapshot, resumesAfter: Bool) {
        self.bringUp = bringUp
        self.snapshot = snapshot
        self.resumesAfter = resumesAfter
    }
}

/// What having a guest execute takes — a boot's start, a session's resume, an
/// installer's run — so no path runs a guest whose session is not marked
/// unsettled (``VMHostState/hasUnsettledSession``), or on a bundle whose
/// suspend slot is still in place.
///
/// Minted only by ``VMOperationContext/executingGuest(_:)`` and
/// ``VMOperationContext/installingGuest(_:)``, once the mark is committed,
/// and by ``VMOperationContext/resumeGuest(_:)`` and
/// ``VMOperationContext/resumeGuestIfPaused(_:)`` for a session already
/// executing under one — each but the installer's recording the guest
/// executing once its call returns: the initializer is `fileprivate`, which
/// `@testable import` does not open. Non-copyable and passed borrowed, so it cannot outlive the call
/// it was minted for.
package struct VMGuestExecution: ~Copyable, Sendable {
    fileprivate init() {}
}

/// What pausing a guest takes, so no path pauses one without the record of
/// it (``VMLifecycle/Session/guest``).
///
/// Minted only by ``VMOperationContext/pauseGuest(_:)`` and
/// ``VMOperationContext/pauseGuestIfRunning(_:)``, which record the guest
/// paused once the pause returns.
package struct VMGuestPause: ~Copyable, Sendable {
    fileprivate init() {}
}

/// The authority one write to a VM's state files acts with, minted only by
/// admission: by ``VMActivity/edit(_:_:)`` for the edit classes it admitted,
/// on every ``VMOperationContext`` for the operation's own writes, and by the
/// activity for its own settling of a session's end.
///
/// Non-copyable and passed borrowed, so it cannot be stored or outlive the
/// admission that minted it.
package struct VMEditPermit: ~Copyable, Sendable {
    /// What admission minted a permit for.
    enum Authority: Sendable, Equatable {
        /// An edit admitted for these classes beside whatever holds the VM.
        case edit(VMEditClasses)
        /// The operation holding the VM, whose admission covers its own
        /// writes whole: while it holds the VM, nothing else is admitted but
        /// the edits its kind declares.
        case operation(VMOperationKind)
        /// The activity settling a session that ended, at rest and under the
        /// run lock: it writes the unsettled-session marker alone.
        case settlement

        /// Whether this authority may write a field any one of `classes`
        /// writes (``VMStateFieldClasses``).
        func mayWrite(_ classes: VMEditClasses) -> Bool {
            switch self {
            case .edit(let admitted): !admitted.isDisjoint(with: classes)
            case .operation: true
            case .settlement: classes == .sessionSettlement
            }
        }
    }

    /// The VM this permit writes.
    let instance: VMInstance
    let authority: Authority

    /// The commits to that VM's state files — the only way to reach them.
    let bundle: VMBundle.StateFiles

    /// What ``VMBundle/StateFiles/init(of:_:)`` asks for, so only a permit can
    /// reach a VM's state files: the initializer is `fileprivate`, which
    /// `@testable import` does not open.
    struct StateFilesKey {
        fileprivate init() {}
    }

    @MainActor
    fileprivate init(instance: VMInstance, authority: Authority) {
        self.instance = instance
        self.authority = authority
        self.bundle = VMBundle.StateFiles(of: instance, authority: authority, StateFilesKey())
    }

    /// Writes the VM's configuration through the library it belongs to
    /// (``VMInstance/onUpdateConfiguration``); a VM no library has wired
    /// changes nothing and is refused as
    /// ``VMLibrary/SettingsRefusal/noLibrary``.
    @MainActor @discardableResult
    package func updateConfiguration(_ mutate: (inout VMConfiguration) -> Void) -> VMLibrary.SettingsWrite {
        instance.onUpdateConfiguration?(self, mutate) ?? .refused(.noLibrary)
    }

    /// ``updateConfiguration(_:)`` for both halves of the settings
    /// (``VMInstance/onUpdateSettings``).
    @MainActor @discardableResult
    func updateSettings(
        configuration: (inout VMConfiguration) -> Void, hostState: (inout VMHostState) -> Void
    ) -> VMLibrary.SettingsWrite {
        instance.onUpdateSettings?(self, configuration, hostState) ?? .refused(.noLibrary)
    }
}

extension VMOperationContext {
    /// The activity a bring-up's own calls act through.
    fileprivate var activityForBringUp: VMActivity { activity }
}

#if DEBUG
extension VMOperationContext {
    fileprivate var activityForTesting: VMActivity { activity }
}
#endif

/// Where an operation leaves the VM — live or at rest, never under another
/// operation or removed.
package enum VMOperationRest: Sendable, Equatable {
    /// Live with the operation's session whose guest has executed, as the
    /// calls that ran it recorded it — or, with no such session, stopped, or
    /// suspended on a slot that survived.
    case live
    /// At rest: suspended while the slot is on disk, this rest otherwise.
    case atRest(VMRestWithoutSlot)
    /// Back where the operation started.
    case asStarted
    /// Powered off: stopped, or suspended on a slot that survived, with the
    /// session's end settled after the commit.
    case poweredOff
}

/// How an operation's body ended. Only ``VMActivity/delete(_:)`` removes a
/// VM.
package enum VMOperationEnding<T> {
    case rest(VMOperationRest, T)
    case failed(VMOperationRest, any Error)
}

extension VMBodyKind {
    /// Where a body that threw leaves the VM: what failed is recorded beside
    /// it (``VMLifecycle/failure``), never where it rests.
    var restAfterFailure: VMOperationRest {
        switch self {
        case .bringUp(.guestStart), .bringUp(.reverting):
            .atRest(.stopped)
        case .bringUp(.settingUp):
            .atRest(.initialBoot)
        case .nonBringUp:
            .asStarted
        }
    }
}

/// What ends a boot owed as a session's continuation before that session
/// ends (``VMFollowUp/Scope/afterSession(_:)``).
package enum VMRestartWithdrawn: Error, Equatable, Sendable {
    /// Another end of the session was asked for and admitted on it.
    case superseded(by: VMSessionEndRequest)
    /// Cancel Restart (``VMActivity/cancelRestart()``).
    case cancelled
}
