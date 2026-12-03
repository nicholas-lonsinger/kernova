import Foundation
import KernovaCommandModel
import KernovaLogging

/// Start, suspend, stop or restart every VM in a set — the one executor
/// behind every door's group action and the launch pass that starts the VMs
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

    /// Takes `action` on each VM in `group` and reports what it did to each —
    /// by ``take(_:on:)``, passing over a VM that other work holds at its
    /// turn.
    ///
    /// Each VM's turn is its own verb with no consent, and with `timeout` for
    /// an action that ``VMGroupAction/takesTimeout``: what it reports for the
    /// VM is what that verb's success or failure means for one VM.
    ///
    /// Asks nothing and moves nothing on screen: a VM whose own verb would
    /// raise a question — a confirmation or its account's password — is
    /// passed by and reported, as is every failure, so the whole of the
    /// outcome is the report. Which VMs the action acts on is
    /// ``VMCapabilityCatalog/groupAction(_:on:)``'s rule. Cancelling the
    /// calling task stops it between VMs, reporting the rest untouched.
    ///
    /// The members are the ones the group holds when the action begins —
    /// once the library has caught up, when `catchingUp`. A smart group's
    /// members stay those: its filter reads the state the action itself
    /// changes. A folder's are checked against the folder at each turn, and
    /// one taken out of it is passed over as
    /// ``VMGroupActionOutcome/PassOver/leftGroup``.
    ///
    /// `catchingUp` is how a script sees what another copy of Kernova did:
    /// the library catches up before the action and each VM at its turn,
    /// through reads that wait out another process's write claim on a bundle.
    /// The app's own Start All and the like pass `false` and act on the VMs
    /// as the library holds them, waiting on no read: each operation still
    /// re-reads a VM's bundle as it takes its run lock.
    ///
    /// - Throws: ``CommandError/invalidArgument(_:)`` for a `timeout` no wait
    ///   can honor, or one given an action that takes none;
    ///   ``CommandError/itemNotFoundOnHost(item:)`` for a group the library
    ///   does not list; and ``CommandError/operationFailed(verb:title:message:recovery:)``
    ///   when the library's groups cannot be read — each before any VM is
    ///   acted on.
    package func groupAction(
        _ action: VMGroupAction, on group: VMGroupReference, timeout: TimeInterval?, catchingUp: Bool
    ) async throws -> VMGroupActionReport {
        try Self.requireUsable(timeout)
        guard timeout == nil || action.takesTimeout else {
            throw CommandError.invalidArgument("A group's \(action.rawValue) takes no timeout.")
        }
        if catchingUp { await library.catchUpWithOtherCopies() }
        let resolved = try self.group(group, verb: action.verb)
        let set = MemberSet(
            members: entries(in: resolved.selection), description: "every VM in '\(resolved.name)'",
            catchesUp: catchingUp,
            holds: { [weak self] entry in self?.isStill(entry.id, in: resolved) ?? false })
        let results = await take(Run(action, timeout: timeout), on: set)
        return VMGroupActionReport(
            action: action, groupKind: resolved.kind, groupID: resolved.id, groupName: resolved.name,
            results: results)
    }

    /// Starts each VM in `marked` — those the launch's library reads found
    /// marked to start automatically (``VMHostState/startsAutomaticallyOnLaunch``,
    /// ``VMLibrary/startLibrary()``) — in library order, and reports what it
    /// did to each: the launch pass, by ``take(_:on:)``.
    ///
    /// The members are what those reads found, so nothing is read again before
    /// the turns: each turn catches its own VM up, and that read decides it. A
    /// VM another copy of Kernova marked after the read is not one of them.
    ///
    /// Unlike a group action, it waits out a VM that other work holds at its
    /// turn — a snapshot a relaunching `kernova` command is taking, say — and
    /// decides it in the step that frees it. A VM no longer marked by then is
    /// passed over as ``VMGroupActionOutcome/PassOver/leftGroup``, and so is
    /// one a bring-up has opened a session on since the library built it
    /// (``VMActivity/hasBegunSession``): the window lists each VM as its read
    /// lands, before this pass runs, so somebody may have started it, and
    /// stopped it, already.
    func startVMsMarkedToStartAutomatically(_ marked: Set<UUID>) async -> [VMGroupActionResult] {
        let set = MemberSet(
            members: library.instances.filter { marked.contains($0.id) }.map(AddressableEntry.vm),
            description: "every VM marked to start automatically", catchesUp: true,
            holds: { entry in
                guard case .vm(let instance) = entry else { return false }
                return instance.hostState.startsAutomaticallyOnLaunch && !instance.activity.hasBegunSession
            })
        return await take(.start(waitsOutBusyVMs: true), on: set)
    }

    /// The VMs one run of the executor takes, fixed when it begins, and the
    /// rule that keeps a member in the set until its turn.
    private struct MemberSet: Sendable {
        let members: [AddressableEntry]
        /// What the log calls the set.
        let description: String
        /// Whether each VM is caught up with another copy of Kernova at its
        /// turn (``VMLibrary/catchUp(_:)``).
        let catchesUp: Bool
        /// Whether `entry`, looked up at its turn, is still in the set.
        let holds: @MainActor @Sendable (AddressableEntry) -> Bool
    }

    /// What one run of the executor does to each member.
    private enum Run: Sendable {
        /// Brings each VM up — deciding it at its turn and passing over one
        /// other work holds then, or, when `waitsOutBusyVMs`, deciding it once
        /// that work ends.
        case start(waitsOutBusyVMs: Bool)
        case suspend
        /// Each VM's Stop, waiting up to `timeout` seconds for its session to
        /// end when given.
        case stop(timeout: TimeInterval?)
        /// Each VM's Restart, its shutdown half bounded by `timeout` when
        /// given.
        case restart(timeout: TimeInterval?)

        /// A group's `action`, which passes over a VM other work holds, its
        /// members' verbs taking `timeout`.
        init(_ action: VMGroupAction, timeout: TimeInterval?) {
            switch action {
            case .start: self = .start(waitsOutBusyVMs: false)
            case .suspend: self = .suspend
            case .stop: self = .stop(timeout: timeout)
            case .restart: self = .restart(timeout: timeout)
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
    }

    /// Takes `run` on each VM in `set` and reports what it did to each, in the
    /// set's order, once every VM is done.
    ///
    /// One VM after another, unless the action
    /// ``VMGroupAction/takesMembersAtOnce``: each guest commits its memory as
    /// it comes up, the platform's cap on running macOS guests is met by the
    /// start that exceeds it, which then fails on its own, and the
    /// machine-identity check every bring-up passes counts a VM still coming
    /// up as live.
    ///
    /// Asks nobody and puts nothing in front of the user: each bring-up is
    /// ``StartPolicy/group``, which begins no guest setup and readies its
    /// display behind whatever the user is looking at, and a VM whose own verb
    /// would raise a question is passed by and reported. A failure is reported
    /// in the result rather than raised — so the caller owes the user one
    /// account of everything left undone.
    ///
    /// Each member is looked up again when its turn comes, caught up with
    /// another copy of Kernova through a read of its bundle where the set
    /// ``MemberSet/catchesUp``, and decided as it stands then: an arrival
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
        if action.takesMembersAtOnce {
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
        if set.catchesUp, case .vm(let instance)? = library.entries.first(where: { $0.id == member.id })?.addressable {
            await library.catchUp(instance)
        }
        guard let entry = library.entries.first(where: { $0.id == member.id })?.addressable else {
            return VMGroupActionResult(vm: summary(member), outcome: .passedOver(reason: .removed))
        }
        guard case .vm(let instance) = entry else {
            guard case .arriving(let arrival) = entry, set.holds(entry) else {
                return VMGroupActionResult(vm: summary(entry), outcome: .passedOver(reason: .leftGroup))
            }
            return VMGroupActionResult(
                vm: summary(entry), outcome: .passedOver(reason: .state(standing: arrival.operation.phrase)))
        }
        let outcome: VMGroupActionOutcome
        switch run {
        case .start(waitsOutBusyVMs: true):
            outcome = await startOnceFree(instance, in: set)
        case .start(waitsOutBusyVMs: false):
            let launched = VMOutcome()
            let turn = takeStartTurn(on: instance, in: set, resolving: launched)
            outcome = report(turn, ended: await launched.ended(), on: instance)
        case .suspend:
            outcome = await settle(.suspend, on: instance, in: set) { try await self.suspend(instance) }
        case .stop(let timeout):
            // Without a deadline the stop is the request alone, which the
            // guest answers its own way.
            outcome = await settle(.stop, on: instance, in: set, asksOnly: timeout == nil) {
                try await self.stop(instance, disposition: .graceful, consent: .none, timeout: timeout)
            }
        case .restart(let timeout):
            // The single-VM verb, asking nothing: a question it raises is
            // reported.
            outcome = await settle(.restart, on: instance, in: set) {
                try await self.restart(
                    .id(instance.id), disposition: .graceful, timeout: timeout, consent: .none)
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
            .passesOver(.state(standing: refusalStanding(instance)))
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
    /// turn takes the VM, which it does by the action's one step. Its
    /// success is the VM asked when `asksOnly`, its verb done otherwise.
    private func settle(
        _ action: VMGroupAction, on instance: VMInstance, in set: MemberSet, asksOnly: Bool = false,
        _ act: () async throws -> Void
    ) async -> VMGroupActionOutcome {
        if case .passesOver(let reason) = turn(of: action, on: instance, in: set) {
            return .passedOver(reason: reason)
        }
        do {
            try await act()
            return asksOnly ? .asked(verb: action.verb) : .done(verb: action.verb)
        } catch {
            return outcome(of: error, takenBy: action.verb, on: instance)
        }
    }

    /// Starts `instance` once no other work holds it: a follow-up on the VM,
    /// so its turn is decided, and its bring-up launched, in the step that
    /// frees it, before anything else can be decided against it — or at once
    /// on a VM nothing holds.
    ///
    /// The follow-up names no request, so nothing joins it before its turn has
    /// decided a start: a start queued behind it is decided on its own once
    /// this turn has passed the VM over or brought it up. A bring-up holding
    /// the VM when the turn comes is waited out, not joined — so one that
    /// fails leaves the turn to decide, and try, the start afresh.
    private func startOnceFree(_ instance: VMInstance, in set: MemberSet) async -> VMGroupActionOutcome {
        // A start until the drained turn decides otherwise: a follow-up that
        // ends before its turn is reported as the start it was.
        var turn = StartTurn.takes(verb: .start)
        let followUp = VMFollowUp(scope: .vm, rank: .ordinary, work: .start) { [weak self, weak instance] outcome in
            guard let self, let instance else { throw CancellationError() }
            turn = self.takeStartTurn(on: instance, in: set, resolving: outcome)
        }
        instance.activity.follow(followUp)
        let ended = await followUp.outcome.ended()
        return report(turn, ended: ended, on: instance)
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
    /// held at its turn is; a restart withdrawn since is the withdrawal of
    /// whoever asked for it, not a failure; anything else failed.
    static func outcome(of refusal: CommandError, takenBy verb: VMVerb) -> VMGroupActionOutcome {
        switch refusal {
        case .confirmationRequired, .guestAccountPasswordRequired:
            .needsAnswer(verb: verb, question: refusal.dto)
        case .restartWithdrawn(let vm, let withdrawal):
            .withdrawn(verb: verb, message: CommandError.restartWithdrawnMessage(vm.name, withdrawal))
        case .heldByAnotherCopy:
            .passedOver(reason: .state(standing: VMStatus.heldByAnotherCopy.phrase))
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
