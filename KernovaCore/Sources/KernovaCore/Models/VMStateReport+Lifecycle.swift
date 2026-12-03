import Foundation
import KernovaCommandModel

extension VMStateReport {
    /// The report of a VM whose stored lifecycle is `lifecycle` — the one
    /// function every surface's report comes from.
    ///
    /// - Parameters:
    ///   - heldByAnotherCopy: Whether this copy last found another copy of
    ///     Kernova holding the VM, which this copy then sees at rest.
    ///   - network: What the live session's network device last reported.
    ///   - agentStatus: How the session's guest agents stand.
    ///   - address: How the guest's address stands.
    @MainActor
    init(
        lifecycle: VMLifecycle, heldByAnotherCopy: Bool, network: VMNetworkAttachment?,
        agentStatus: VMAgentStatus?, address: GuestAddressReading
    ) {
        let (status, failureMessage) = Self.status(of: lifecycle, heldByAnotherCopy: heldByAnotherCopy)
        self.init(
            status: status, failureMessage: failureMessage, operation: lifecycle.holdingOperation,
            owed: lifecycle.owedRequests, session: lifecycle.sessionReport, network: network,
            agentStatus: agentStatus, address: address)
    }

    /// What a VM whose lifecycle is `lifecycle` is — the report's
    /// ``status`` — and the message of the failure it rests in: what it
    /// stands on whatever holds it, unless another copy of Kernova holds it.
    static func status(
        of lifecycle: VMLifecycle, heldByAnotherCopy: Bool
    ) -> (status: VMStatus, failureMessage: String?) {
        if heldByAnotherCopy { return (.heldByAnotherCopy, nil) }
        return status(of: lifecycle.standingSettled)
    }

    /// What a VM settled at `settled` is, and the message of the failure it
    /// rests in.
    fileprivate static func status(of settled: VMLifecycle.Settled) -> (status: VMStatus, failureMessage: String?) {
        switch settled {
        case .rests(.stopped), .removed: (.stopped, nil)
        case .rests(.initialBoot): (.initialBoot, nil)
        case .rests(.failed(let message)): (.failed, message)
        case .rests(.suspended): (.suspended, nil)
        case .live(let guest): (guest == .paused ? .paused : .running, nil)
        }
    }
}

extension VMLifecycle {
    /// The state admission decides a request on the VM against
    /// (``settledBasis(slotOnDisk:)``), as a refusal by state says it after
    /// "is": what that basis is while the VM stands there — nothing holds it,
    /// or the operation holding it was admitted where it still stands, its
    /// guest paused under it or not — and otherwise what is taking the VM
    /// from there: the Force Stop in flight on its session, or the operation
    /// whose session has ended or come up since it was admitted.
    func refusalStanding(heldByAnotherCopy: Bool) -> String {
        if heldByAnotherCopy { return VMStatus.heldByAnotherCopy.phrase }
        guard let operation, let holder else { return VMStateReport.status(of: standingSettled).status.phrase }
        let standsWhereAdmitted =
            switch (operation.admittedFrom, standingSettled) {
            case (.live, .live): true
            case (let admitted, let standing): admitted == standing
            }
        guard sessionEnd == nil, pendingForceStop == nil, standsWhereAdmitted else {
            return holdingOperation(holder).phrase
        }
        return VMStateReport.status(of: operation.admittedFrom).status.phrase
    }

    /// The operation holding the VM as every surface names it, `nil` while
    /// none does.
    var holdingOperation: VMHoldingOperation? {
        holder.map(holdingOperation)
    }

    /// The operation of `kind` holding the VM as every surface names it — a
    /// revert by whether it is the one to the Ephemeral baseline.
    func holdingOperation(_ kind: VMOperationKind) -> VMHoldingOperation {
        VMHoldingOperation(kind, revertsToBaseline: operation?.restoresEphemeralBaseline == true)
    }

    /// The session in memory as every surface reports it, `nil` while none
    /// is.
    fileprivate var sessionReport: VMSessionReport? {
        guard let session else {
            return sessionID.map {
                VMSessionReport(id: $0, guest: .notStarted, pendingStop: nil, shutdownRequestInFlight: false)
            }
        }
        let pending: VMPendingStop? =
            switch pendingStop {
            case .forceStop?: .forceStop
            case .byOperation?: .byOperation
            case nil: nil
            }
        return VMSessionReport(
            id: session.id, guest: session.guest == .paused ? .paused : .executing, pendingStop: pending,
            shutdownRequestInFlight: session.stopRequestInFlight)
    }
}

extension VMHoldingOperation {
    /// The name of an operation of `kind`; a revert's names whether it
    /// `revertsToBaseline`.
    init(_ kind: VMOperationKind, revertsToBaseline: Bool) {
        self =
            switch kind {
            case .bringUp(.guestStart(.starting)): .starting
            case .bringUp(.guestStart(.restoringSavedState)): .restoringSavedState
            case .bringUp(.settingUp(.macOSInstall)): .installingMacOS
            case .bringUp(.settingUp(.linuxImageDownload)): .downloadingInstallerImage
            case .bringUp(.reverting): revertsToBaseline ? .revertingToBaseline : .revertingToSnapshot
            case .pausing: .pausing
            case .resuming: .resuming
            case .saving: .suspending
            case .capturingSnapshot: .takingSnapshot
            case .deletingSnapshot: .deletingSnapshot
            case .attachingUSB: .attachingUSBAccessory
            case .detachingUSB: .detachingUSBAccessory
            case .reconcilingMedia: .updatingRemovableMedia
            case .forceStopping: .forceStopping
            case .discardingSavedState: .discardingSavedState
            case .deleting: .deleting
            case .creatingStorageDisk: .creatingStorageDisk
            case .removingStorageDisk: .removingStorageDisk
            case .creatingRemovableMedia: .creatingRemovableDisk
            case .copyingOut: .cloning
            }
    }
}

extension VMLifecycle {
    /// The requests someone made that Kernova owes the VM, in the order they
    /// are owed, each named once.
    fileprivate var owedRequests: [VMOwedWork] {
        owed.compactMap { VMOwedWork($0.work) }.reduce(into: []) { named, work in
            if !named.contains(work) { named.append(work) }
        }
    }
}

extension VMOwedWork {
    /// The request a follow-up doing `work` carries out, `nil` for work
    /// Kernova owes on its own account.
    init?(_ work: VMFollowUp.Work) {
        switch work {
        case .start, .afterRestoration(.start): self = .start
        case .afterRestoration(.resume): self = .resume
        case .afterRestoration(.takeSnapshot): self = .takeSnapshot
        case .afterRestoration(.clone): self = .clone
        case .restartBoot: self = .restart
        case .ephemeralBaselineRevert, .sleepPause, .wakeResume, .mediaReconcile, .accessoryAttach: return nil
        }
    }
}

extension VMNetworkAttachment {
    /// The attachment a live network device reported as `state`, of a VM
    /// whose settings join `joined`: a Bridged VM on its own NAT network is on
    /// its fallback, which for any other VM is the network chosen.
    init(_ state: NetworkAttachmentState, joined: VMJoinedNetwork?) {
        switch state {
        case .attached(let plan):
            self = joined == .bridged && plan == .bridgedFallback ? .bridgedFallback : .attached
        case .detached(let retrying):
            self = retrying ? .detachedRetrying : .detached
        }
    }
}
