import Foundation
import KernovaCommandModel
import KernovaLogging

/// Start, suspend, stop or restart every VM in a set — the one executor
/// behind every door's group action — and the launch's start of each VM
/// marked to start automatically.
extension VMCommandCore {
    /// How many of the VMs in `group` each action acts on — what the actions'
    /// menu items count, by the rule the actions themselves act by
    /// (``VMCapabilityCatalog/groupAction(_:on:)``).
    ///
    /// Reads only what this copy already holds in memory and touches no disk —
    /// the View menu counts these while AppKit matches key equivalents. So a
    /// count is as current as the sidebar's rows: what another copy of Kernova
    /// holds or wrote shows once the library next catches up with it
    /// (``VMLibrary/catchUpWithOtherCopies()``), and the action itself decides
    /// each VM afresh.
    ///
    /// - Throws: what ``groupAction(_:on:)`` throws before acting on any VM.
    func concernedCounts(in group: VMGroupReference) throws -> [VMGroupAction: Int] {
        let instances = entries(in: try heldGroup(group, verb: .groups).selection).compactMap { entry in
            if case .vm(let instance) = entry { instance } else { nil }
        }
        return Dictionary(
            uniqueKeysWithValues: VMGroupAction.allCases.map { action in
                let acted = instances.count { instance in
                    if case .acts = turn(of: action, on: instance) { true } else { false }
                }
                return (action, acted)
            })
    }

    /// Takes `action` on each VM in `group`, one after another, and reports
    /// what it did to each — by ``take(_:on:)``, passing over a VM that other
    /// work holds at its turn.
    ///
    /// Asks nothing and moves nothing on screen: a VM whose own verb would
    /// raise a question — a confirmation or its account's password — is
    /// passed by and reported, as is every failure, so the whole of the
    /// outcome is the report. Which VMs the action acts on is
    /// ``VMCapabilityCatalog/groupAction(_:on:)``'s rule. Cancelling the
    /// calling task stops it between VMs, reporting the rest untouched.
    ///
    /// The members are the ones the group holds once no bundle read under way
    /// can add one (``awaitReads(changing:)``) and the library has caught up,
    /// when the action begins. A smart group's members stay those: its
    /// filter reads the state the action itself changes. A folder's are
    /// checked against the folder at each turn, and one taken out of it is
    /// passed over as ``VMGroupActionOutcome/PassOver/leftGroup``.
    ///
    /// - Throws: ``CommandError/itemNotFoundOnHost(item:)`` for a group the
    ///   library does not list, and ``CommandError/operationFailed(verb:title:message:recovery:)``
    ///   when the library's groups cannot be read — both before any VM is
    ///   acted on.
    package func groupAction(_ action: VMGroupAction, on group: VMGroupReference) async throws -> VMGroupActionReport {
        await awaitReads(changing: try self.group(group, verb: action.verb).selection.subject)
        await library.catchUpWithOtherCopies()
        let resolved = try self.group(group, verb: action.verb)
        let set = MemberSet(
            members: entries(in: resolved.selection), description: "every VM in '\(resolved.name)'",
            holds: { [weak self] entry in self?.isStill(entry.id, in: resolved) ?? false })
        let results = await take(Run(action), on: set)
        return VMGroupActionReport(
            action: action, groupKind: resolved.kind, groupID: resolved.id, groupName: resolved.name,
            results: results)
    }

    /// Starts `instance`, a VM a launch read has just adopted that its host
    /// state marks to start automatically (``VMLibrary/onMarkedToStartAtLaunch``)
    /// — decided in this step, before anything else can act on it, once the
    /// app has armed the launch's starts (``armLaunchStarts()``), and in the
    /// arming step for a VM adopted before then.
    ///
    /// The start waits out work that holds the VM — the return to its
    /// Ephemeral baseline the launch owed an unsettled session, or a snapshot
    /// a relaunching `kernova` command is taking — and is decided in the step
    /// that frees it: a VM no longer marked by then is passed over. What a
    /// start left undone goes to ``onLaunchStartsUndone``, gathered with what
    /// every other start then under way left, once the last of them ends.
    func startAtLaunch(_ instance: VMInstance) {
        guard launchStarts.isArmed else {
            launchStarts.waiting.append(instance)
            return
        }
        let set = MemberSet(
            members: [.vm(instance)], description: "'\(instance.name)', marked to start automatically",
            holds: { entry in
                if case .vm(let instance) = entry { instance.hostState.startsAutomaticallyOnLaunch } else { false }
            })
        logger.log(.notice, "start on \(set.description, privacy: .public)")
        let started = startOnceFree(instance, in: set)
        launchStarts.inFlight += 1
        Task {
            let result = VMGroupActionResult(vm: summary(instance), outcome: await started())
            launchStarts.undone += [result].undone
            launchStarts.inFlight -= 1
            guard launchStarts.inFlight == 0, !launchStarts.undone.isEmpty else { return }
            let undone = launchStarts.undone
            launchStarts.undone = []
            onLaunchStartsUndone?(undone)
        }
    }

    /// Lets the launch start the VMs marked to start automatically
    /// (``startAtLaunch(_:)``): each one already adopted on the next
    /// main-actor turn, and each later one as its read adopts it. Once per
    /// process; a later call does nothing.
    package func armLaunchStarts() {
        guard !launchStarts.isArmed else { return }
        launchStarts.isArmed = true
        let waiting = launchStarts.waiting
        launchStarts.waiting = []
        Task {
            for instance in waiting where library.instances.contains(where: { $0 === instance }) {
                startAtLaunch(instance)
            }
        }
    }

    /// The VMs one run of the executor takes, fixed when it begins, and the
    /// rule that keeps a member in the set until its turn.
    private struct MemberSet: Sendable {
        let members: [AddressableEntry]
        /// What the log calls the set.
        let description: String
        /// Whether `entry`, re-read at its turn, is still in the set.
        let holds: @MainActor @Sendable (AddressableEntry) -> Bool
    }

    /// What one run of the executor does to each member, passing over one
    /// that other work holds at its turn.
    private enum Run: Sendable {
        case start
        case suspend
        case stop
        case restart

        init(_ action: VMGroupAction) {
            switch action {
            case .start: self = .start
            case .suspend: self = .suspend
            case .stop: self = .stop
            case .restart: self = .restart
            }
        }

        var action: VMGroupAction {
            switch self {
            case .start: .start
            case .suspend: .suspend
            case .stop: .stop
            case .restart: .restart
            }
        }

        /// Whether the run takes every member at once rather than one after
        /// another.
        ///
        /// A restart waits for its guest to power off, which a guest can hold
        /// for as long as it likes — an unsaved document's prompt, a desktop
        /// that ignores the power button with nobody at its screen — so one
        /// guest's wait must not hold back the next. The reasons the other runs
        /// go in turn do not reach it: each guest it boots already held its
        /// memory and its place under the platform's cap, and its identity was
        /// live before the restart began.
        var takesMembersAtOnce: Bool {
            switch self {
            case .restart: true
            case .start, .suspend, .stop: false
            }
        }
    }

    /// Takes `run` on each VM in `set` and reports what it did to each, in the
    /// set's order, once every VM is done.
    ///
    /// One VM after another, unless the run ``Run/takesMembersAtOnce``: each
    /// guest commits its memory as it comes up, the platform's cap on running
    /// macOS guests is met by the start that exceeds it, which then fails on
    /// its own, and the machine-identity check every bring-up passes counts a
    /// VM still coming up as live.
    ///
    /// Asks nobody and puts nothing in front of the user: each bring-up is
    /// ``StartPolicy/group``, which begins no guest setup and readies its
    /// display behind whatever the user is looking at, and a VM whose own verb
    /// would raise a question is passed by and reported. A failure is reported
    /// in the result rather than raised — so the caller owes the user one
    /// account of everything left undone.
    ///
    /// Each member is looked up again when its turn comes, caught up with
    /// another copy of Kernova through a read of its bundle
    /// (``VMLibrary/catchUp(_:)``), and decided as it stands then: an arrival
    /// that has become a VM is acted on, a VM the action stopped concerning is
    /// passed over, one that has left the set is passed over as
    /// ``VMGroupActionOutcome/PassOver/leftGroup``, and one that has left the
    /// library as ``VMGroupActionOutcome/PassOver/removed``.
    ///
    /// Cancelling the calling task — a client hanging up — stops the run
    /// between VMs: the VM in hand finishes, and every later one is reported as
    /// passed over, untouched; a run taking its members at once lets every VM
    /// already in hand finish.
    private func take(_ run: Run, on set: MemberSet) async -> [VMGroupActionResult] {
        let action = run.action
        // A run over no VM moves nothing, so its records are routine progress.
        let level: KernovaLogLevel = set.members.isEmpty ? .info : .notice
        logger.log(
            level,
            "\(action.rawValue, privacy: .public) on \(set.description, privacy: .public): \(set.members.count, privacy: .public) VM(s)"
        )
        var results: [VMGroupActionResult] = []
        if run.takesMembersAtOnce {
            results = await withTaskGroup(of: (Int, VMGroupActionResult).self) { group in
                for (index, member) in set.members.enumerated() {
                    group.addTask { (index, await self.turnResult(of: run, on: member, in: set)) }
                }
                var byIndex: [Int: VMGroupActionResult] = [:]
                for await finished in group { byIndex[finished.0] = finished.1 }
                return set.members.indices.compactMap { byIndex[$0] }
            }
        } else {
            for member in set.members {
                results.append(await turnResult(of: run, on: member, in: set))
            }
        }
        logger.log(
            level,
            "\(action.rawValue, privacy: .public) on \(set.description, privacy: .public) finished\(Task.isCancelled ? " after a cancel" : "", privacy: .public) — \(results.undone.count, privacy: .public) of \(results.count, privacy: .public) VM(s) undone"
        )
        return results
    }

    /// What `run` does to `member` of `set` when its turn comes: nothing, once
    /// the calling task is cancelled.
    private func turnResult(
        of run: Run, on member: AddressableEntry, in set: MemberSet
    ) async -> VMGroupActionResult {
        guard !Task.isCancelled else {
            let current = library.entries.first { $0.id == member.id }?.addressable ?? member
            return VMGroupActionResult(vm: summary(current), outcome: .passedOver(reason: .cancelled))
        }
        return await result(of: run, on: member, in: set)
    }

    /// What `run` does to `member` of `set`, looked up, caught up and decided
    /// at its turn.
    private func result(
        of run: Run, on member: AddressableEntry, in set: MemberSet
    ) async -> VMGroupActionResult {
        if case .vm(let instance)? = library.entries.first(where: { $0.id == member.id })?.addressable {
            await library.catchUp(instance)
        }
        guard let entry = library.entries.first(where: { $0.id == member.id })?.addressable else {
            return VMGroupActionResult(vm: summary(member), outcome: .passedOver(reason: .removed))
        }
        guard case .vm(let instance) = entry else {
            let reason: VMGroupActionOutcome.PassOver = set.holds(entry) ? .state : .leftGroup
            return VMGroupActionResult(vm: summary(entry), outcome: .passedOver(reason: reason))
        }
        let outcome: VMGroupActionOutcome
        switch run {
        case .start:
            let launched = VMOutcome()
            let turn = takeStartTurn(on: instance, in: set, resolving: launched)
            outcome = report(turn, ended: await launched.ended(), on: instance)
        case .suspend:
            outcome = await settle(.suspend, on: instance, in: set) { try await self.suspend(instance) }
        case .stop:
            outcome = await settle(.stop, on: instance, in: set) {
                try await self.stop(instance, disposition: .graceful, consent: .none, timeout: nil)
            }
        case .restart:
            // The single-VM verb, asking nothing: a question it raises is
            // reported.
            outcome = await settle(.restart, on: instance, in: set) {
                try await self.restart(
                    .id(instance.id), disposition: .graceful, timeout: nil, consent: .none)
            }
        }
        return VMGroupActionResult(vm: summary(instance), outcome: outcome)
    }

    /// Whether the member `id` is still in `group`: for a folder, as this copy
    /// holds it in memory — and as it was when the action began while its
    /// file is unreadable; a smart group's members are fixed at the start.
    private func isStill(_ id: UUID, in group: VMResolvedGroup) -> Bool {
        guard group.kind == .folder, let folders = library.organization.folders else { return true }
        return folders.first { $0.id == group.id }?.members.contains(id) ?? false
    }

    /// Where `instance` stands for `action`: the step the action takes it by,
    /// or why the action passes it over.
    private enum Turn {
        case acts(VMCapabilityCatalog.GroupActionStep)
        case passesOver(VMGroupActionOutcome.PassOver)
    }

    /// Where `instance` stands for `action` now, by
    /// ``VMCapabilityCatalog/groupAction(_:on:)``.
    private func turn(of action: VMGroupAction, on instance: VMInstance) -> Turn {
        switch capabilities.groupAction(action, on: instance) {
        case .acts(let step):
            .acts(step)
        case .passedOverByState:
            .passesOver(.state)
        case .owesGuestSetup:
            .passesOver(.guestSetup)
        case .refused(let reason):
            .passesOver(.refused(error: commandError(for: reason, on: instance, verb: action.verb).dto))
        }
    }

    /// Where `instance` stands for `action` as a member of `set` now.
    private func turn(of action: VMGroupAction, on instance: VMInstance, in set: MemberSet) -> Turn {
        guard set.holds(.vm(instance)) else { return .passesOver(.leftGroup) }
        return turn(of: action, on: instance)
    }

    /// What a suspend, a stop or a restart, `action`, does to `instance`,
    /// decided now: `act` — the plain verb, with no consent — when the
    /// turn takes the VM, which it does by the action's one step.
    private func settle(
        _ action: VMGroupAction, on instance: VMInstance, in set: MemberSet,
        _ act: () async throws -> Void
    ) async -> VMGroupActionOutcome {
        if case .passesOver(let reason) = turn(of: action, on: instance, in: set) {
            return .passedOver(reason: reason)
        }
        do {
            try await act()
            return .done(verb: action.verb)
        } catch {
            return outcome(of: error, takenBy: action.verb, on: instance)
        }
    }

    /// Starts `instance` once no other work holds it: a follow-up on the VM,
    /// queued now, so its turn is decided, and its bring-up launched, in the
    /// step that frees it, before anything else can be decided against it —
    /// or in this step on a VM nothing holds. Answers what reports the start
    /// once it has ended.
    ///
    /// The follow-up names no request, so nothing joins it before its turn has
    /// decided a start: a start queued behind it is decided on its own once
    /// this turn has passed the VM over or brought it up. A bring-up holding
    /// the VM when the turn comes is waited out, not joined — so one that
    /// fails leaves the turn to decide, and try, the start afresh.
    private func startOnceFree(
        _ instance: VMInstance, in set: MemberSet
    ) -> @MainActor () async -> VMGroupActionOutcome {
        // A start until the drained turn decides otherwise: a follow-up that
        // ends before its turn is reported as the start it was.
        let turn = StartTurnRecord()
        let followUp = VMFollowUp(scope: .vm, rank: .ordinary) { [weak self, weak instance] outcome in
            guard let self, let instance else { throw CancellationError() }
            turn.value = self.takeStartTurn(on: instance, in: set, resolving: outcome)
        }
        instance.activity.follow(followUp)
        return { [self] in
            // Read once it has ended: the turn decides when its follow-up drains.
            let ended = await followUp.outcome.ended()
            return report(turn.value, ended: ended, on: instance)
        }
    }

    /// What a start's turn decided, once its follow-up drains.
    @MainActor
    private final class StartTurnRecord {
        var value = StartTurn.takes(verb: .start)
    }

    /// What a start's turn decided for a VM.
    private enum StartTurn {
        /// The turn passed the VM over, for `reason`.
        case passesOver(VMGroupActionOutcome.PassOver)
        /// The turn took the VM by `verb`'s bring-up.
        case takes(verb: VMVerb)
    }

    /// Takes a start's turn on `instance` as a member of `set`: decides it now
    /// and, when the turn takes the VM, launches the ``StartPolicy/group``
    /// bring-up its standing names — its Resume or its Start.
    ///
    /// `outcome` resolves as the turn ends: with the bring-up's end, with the
    /// refusal its launch raised, or at once when the turn passes the VM over.
    private func takeStartTurn(
        on instance: VMInstance, in set: MemberSet, resolving outcome: VMOutcome
    ) -> StartTurn {
        let step: VMCapabilityCatalog.GroupActionStep
        switch turn(of: .start, on: instance, in: set) {
        case .passesOver(let reason):
            outcome.resolve(.success(()))
            return .passesOver(reason)
        case .acts(let acting):
            step = acting
        }
        do {
            if step == .resume {
                try launchResume(instance, policy: .group, resolving: outcome)
            } else {
                try startNow(instance, recovery: false, policy: .group, resolving: outcome)
            }
        } catch {
            outcome.resolve(.failure(error))
        }
        return .takes(verb: step.verb)
    }

    /// What a run reports for `instance` once the start turn `turn` decided
    /// has `ended`.
    private func report(
        _ turn: StartTurn, ended: Result<Void, any Error>, on instance: VMInstance
    ) -> VMGroupActionOutcome {
        switch (turn, ended) {
        case (.passesOver(let reason), _):
            .passedOver(reason: reason)
        case (.takes(let verb), .success):
            .done(verb: verb)
        case (.takes(let verb), .failure(let error)):
            outcome(of: error, takenBy: verb, on: instance)
        }
    }

    /// What a run reports for `instance`, whose verb `verb` ended with
    /// `error`.
    ///
    /// A start that would begin a guest setup, and a VM that left the library
    /// while its turn waited, are passed over; anything else is read by
    /// ``outcome(of:takenBy:)``.
    private func outcome(
        of error: any Error, takenBy verb: VMVerb, on instance: VMInstance
    ) -> VMGroupActionOutcome {
        if error is UnattendedGuestSetupRefusal { return .passedOver(reason: .guestSetup) }
        if let refused = error as? VMAdmissionRefusal, refused.refusal == .removed {
            return .passedOver(reason: .removed)
        }
        return Self.outcome(of: bringUpFailure(error, verb: verb, on: instance), takenBy: verb)
    }

    /// What a group action reports for a VM whose verb `verb` refused or
    /// failed with `refusal`.
    ///
    /// A question becomes the VM's account of what to answer; the app quitting
    /// is nobody's failure, so nobody is told about it; a VM another copy of
    /// Kernova took after its turn read it free is passed over, as one found
    /// held at its turn is; anything else failed.
    static func outcome(of refusal: CommandError, takenBy verb: VMVerb) -> VMGroupActionOutcome {
        switch refusal {
        case .confirmationRequired, .guestAccountPasswordRequired:
            .needsAnswer(verb: verb, question: refusal.dto)
        case .heldByAnotherCopy:
            .passedOver(reason: .state)
        case .terminating:
            .passedOver(reason: .refused(error: refusal.dto))
        default:
            .failed(error: refusal.dto)
        }
    }
}

extension VMGroupActionReport {
    /// The failure the action answers with when it left a VM it concerned
    /// undone — ``undoneTitle`` over ``undoneMessage(in:)`` in `vocabulary` —
    /// or `nil` when it left none.
    package func undoneFailure(in vocabulary: VMVerbVocabulary) -> CommandError? {
        guard !undone.isEmpty else { return nil }
        return .operationFailed(verb: action.verb, title: undoneTitle, message: undoneMessage(in: vocabulary))
    }
}

/// Where the launch's starts of the VMs marked to start automatically stand
/// (``VMCommandCore/startAtLaunch(_:)``).
@MainActor
final class VMLaunchStarts {
    /// Whether the app has armed the starts (``VMCommandCore/armLaunchStarts()``).
    fileprivate(set) var isArmed = false
    /// The VMs adopted marked before the starts were armed, in the order their
    /// reads adopted them.
    fileprivate var waiting: [VMInstance] = []
    /// How many starts are under way.
    fileprivate var inFlight = 0
    /// What the starts that have ended left undone, since the last account of
    /// it.
    fileprivate var undone: [VMGroupActionResult] = []
}
