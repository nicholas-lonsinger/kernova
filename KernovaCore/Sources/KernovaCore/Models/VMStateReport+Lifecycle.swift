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
            owed: lifecycle.owed.map { VMOwedWork($0.work) }, session: lifecycle.sessionReport, network: network,
            agentStatus: agentStatus, address: address)
    }

    /// What a VM whose lifecycle is `lifecycle` is — the report's
    /// ``status`` — and the message of the failure it rests in: what it
    /// stands on whatever holds it, unless another copy of Kernova holds it.
    static func status(
        of lifecycle: VMLifecycle, heldByAnotherCopy: Bool
    ) -> (status: VMStatus, failureMessage: String?) {
        if heldByAnotherCopy { return (.heldByAnotherCopy, nil) }
        return switch lifecycle.standing {
        case .rests(.stopped), .removed: (.stopped, nil)
        case .rests(.initialBoot): (.initialBoot, nil)
        case .rests(.failed(let message)): (.failed, message)
        case .rests(.suspended): (.suspended, nil)
        case .live(let session): (session.guest == .paused ? .paused : .running, nil)
        }
    }
}

extension VMLifecycle {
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

extension VMOwedWork {
    /// The name of a follow-up doing `work`: a request waiting out the
    /// return to the Ephemeral baseline by the request.
    init(_ work: VMFollowUp.Work) {
        self =
            switch work {
            case .start, .afterRestoration(.start?): .start
            case .afterRestoration(.resume?): .resume
            case .afterRestoration: .request
            case .restartBoot: .restart
            case .ephemeralBaselineRevert: .baselineRevert
            case .sleepPause: .pauseForSleep
            case .wakeResume: .resumeAfterWake
            case .mediaReconcile: .removableMediaUpdate
            case .accessoryAttach: .usbAccessoryAttach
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
