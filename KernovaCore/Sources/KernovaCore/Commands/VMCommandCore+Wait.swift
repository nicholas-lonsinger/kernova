import Foundation
import KernovaCommandModel

/// The wait verb: a VM meeting a ``WaitCondition``.
extension VMCommandCore {
    /// Suspends until the VM `selector` names meets `condition`, answering its
    /// `info` read as it stands then — at once, for a VM already meeting it.
    ///
    /// The condition is read in the step that arms the observation of what it
    /// reads, so no change can land between the two and be missed. A create,
    /// clone or import still writing the VM is waited through to the VM it
    /// becomes.
    ///
    /// Ends without the condition:
    /// - when the VM fails, with
    ///   ``CommandError/operationFailed(verb:title:message:recovery:)``
    ///   carrying the failure's own message — a create, clone or import's
    ///   included. A failure recorded before the wait began does not end it: a
    ///   failed VM can be started from there.
    /// - when the VM leaves the library otherwise, with ``WaitEnding/removed``.
    /// - for ``WaitCondition/address``, at once — at the start included —
    ///   when Kernova can see no address for the guest as the VM is
    ///   configured, with ``WaitEnding/noAddressToWaitFor(_:)``; when the VM
    ///   is at rest, with ``WaitEnding/notRunning``; and when another copy of
    ///   Kernova holds it, with ``CommandError/heldByAnotherCopy(vm:)``. It
    ///   reads only where the VM is now: one an operation holds is waited
    ///   through until it rests, whatever follows the operation.
    /// - when `timeout` seconds pass first, with ``WaitEnding/timedOut(seconds:)``.
    /// - when the caller is cancelled, with `CancellationError`.
    package func wait(
        _ selector: VMSelector, until condition: WaitCondition, timeout: TimeInterval
    ) async throws -> VMInfo {
        try Self.requireUsable(timeout)
        var start = try resolveEntry(selector)
        if let instance = start.vm {
            await library.catchUp(instance)
            start = try resolveEntry(.id(instance.id))
        }
        let id = start.id
        let priorFailure = start.vm?.activity.lastFailure?.id
        let reading: @MainActor () -> WaitReading? = { [self] in
            guard let entry = library.entries.first(where: { $0.id == id })?.addressable else { return .removed }
            if let current = entry.vm, let failure = current.activity.lastFailure, failure.id != priorFailure,
                let message = reportedMessage(of: failure, on: current)
            {
                return .ended(.operationFailed(verb: .wait, message: message))
            }
            switch standing(of: entry, against: condition) {
            case .met:
                return .met(info(entry))
            case .unmet:
                return nil
            case .unreachable(let ending):
                return .ended(.waitEnded(vm: summary(entry), condition: condition, ending: ending))
            case .heldByAnotherCopy:
                return .ended(.heldByAnotherCopy(vm: summary(entry)))
            }
        }
        let deadline = ObservedChangeDeadline(seconds: timeout, clock: clock)
        guard let ended = try await waitForObservedValue(reading, before: deadline) else {
            let current = library.entries.first(where: { $0.id == id })?.addressable ?? start
            throw CommandError.waitEnded(
                vm: summary(current), condition: condition, ending: .timedOut(seconds: timeout))
        }
        switch ended {
        case .met(let info): return info
        case .ended(let error): throw error
        case .removed: throw await removal(of: start, waitingFor: condition)
        }
    }

    /// What a wait whose VM left the library throws: the failure of the
    /// create, clone or import `start` was, when that is how it left, else
    /// ``WaitEnding/removed``.
    ///
    /// The arrival's outcome is read once its row has gone, which the library
    /// removes as that outcome settles.
    private func removal(of start: AddressableEntry, waitingFor condition: WaitCondition) async -> CommandError {
        if case .arriving(let arrival) = start, case .failure(let error) = await arrival.settled.result,
            let message = arrival.failure(for: error)?.operationFailureMessage
        {
            return .operationFailed(verb: .wait, message: message)
        }
        return .waitEnded(vm: summary(start), condition: condition, ending: .removed)
    }

    /// What a wait ended by `recorded`, a failure of `instance`, says of it: a
    /// session's end in Virtualization's own words, and an operation's in the
    /// words its verb gave its caller — ``bringUpFailure(_:verb:on:)`` for a
    /// Start or Resume, ``failure(_:verb:on:)`` for a Suspend — unrecorded;
    /// `nil` for a refusal, after which nothing about the VM moved.
    private func reportedMessage(of recorded: VMFailure, on instance: VMInstance) -> String? {
        switch recorded.cause {
        case .sessionStoppedWithError(let message):
            return message
        case .operation(let verb, let error):
            let reported: CommandError
            switch error {
            case is VMAdmissionRefusal:
                return nil
            case let command as CommandError:
                reported = command
            default:
                reported =
                    verb == .suspend
                    ? failure(error, verb: verb, on: instance) : ranAndFailed(error, verb: verb, on: instance)
            }
            return reported.operationFailureMessage
        }
    }

    /// How the library row `entry` stands against `condition` now. A row still
    /// being written runs nothing and is not at rest, so an address wait
    /// outlives it: the step that adopts its VM admits a create's start before
    /// the VM can be read at rest.
    private func standing(of entry: AddressableEntry, against condition: WaitCondition) -> WaitStanding {
        let addresses = library.guestAddresses
        switch (condition, entry) {
        case (.running, .vm(let instance)):
            // Its guest executing, and no operation holding the VM: one that
            // holds it refuses as busy the verbs a caller waits to send.
            return instance.lifecycle.settled == .live(.executing) ? .met : .unmet
        case (.stopped, .vm(let instance)):
            // At rest, and no operation holding the VM: one that holds it
            // reads stopped once the guest powers off under it, before the
            // revert or boot it owes is admitted. A VM another copy of Kernova
            // holds rests here as this copy last read it, which says nothing
            // of what that copy has done with it.
            return instance.lifecycle.settled == .rests(.stopped) && !instance.heldByAnotherCopy ? .met : .unmet
        case (.agent, .vm(let instance)):
            return instance.agentPresentation?.status.endsAWaitForTheAgent == true ? .met : .unmet
        case (.address, .vm(let instance)):
            return Self.standing(of: addresses.reading(for: instance), atRest: instance.lifecycle.isAtRest)
        case (.address, .arriving(let arrival)):
            return Self.standing(of: addresses.reading(arrivingAs: arrival.configuration), atRest: false)
        case (.running, .arriving), (.stopped, .arriving), (.agent, .arriving):
            return .unmet
        }
    }

    /// How a guest address reading `reading`, of a VM `atRest` or not,
    /// stands against ``WaitCondition/address``.
    ///
    /// Reads no prediction of what comes next: a VM with no guest that an
    /// operation holds, or that is still being written, is unmet whether or
    /// not a start follows, because the step that ends an operation admits
    /// the start owed after it before the VM can be read at rest.
    private static func standing(of reading: GuestAddressReading, atRest: Bool) -> WaitStanding {
        switch reading {
        case .observed: .met
        case .notSeen: .unmet
        case .notRunning: atRest ? .unreachable(.notRunning) : .unmet
        case .heldByAnotherCopy: .heldByAnotherCopy
        case .unobservable(let reason): .unreachable(.noAddressToWaitFor(reason))
        }
    }
}

extension AgentStatus {
    /// Whether a wait for ``WaitCondition/agent`` ends on an agent in this
    /// status: one connected and current alone. An agent out of date, or of a
    /// standing this build can't judge, can't be relied on to behave like the
    /// one this build ships, which is what a caller waiting for it is about to
    /// use.
    var endsAWaitForTheAgent: Bool {
        switch self {
        case .agent(.current): true
        case .waiting, .agent(.connected), .agent(.outdated), .agent(.reinstallNeeded), .agent(.updating),
            .agent(.disconnected):
            false
        }
    }
}

/// Where a wait stands at one reading of the library, once it is over.
private enum WaitReading: Sendable {
    /// The VM met the condition, read as it stood then.
    case met(VMInfo)
    /// The wait ended without it.
    case ended(CommandError)
    /// The VM's row left the library.
    case removed
}

/// How one library row stands against a ``WaitCondition``.
private enum WaitStanding {
    case met
    case unmet
    /// No change a wait can see meets it, as the ending says.
    case unreachable(WaitEnding)
    /// Another copy of Kernova holds the VM, so this copy sees nothing of its
    /// guest to meet the condition with.
    case heldByAnotherCopy
}
