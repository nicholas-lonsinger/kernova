import Foundation

/// How a start reached the guest — the bring-up admission chose, reported so
/// no caller has to predict it.
///
/// A restore consumes the save file, so once the start is over nothing
/// distinguishes the three; the start that took the branch is the only thing
/// that can say which it was.
package enum GuestStartRoute: Equatable, Sendable {
    /// Booted the guest from its disks.
    case coldBoot
    /// The cold boot a Recovery start performs, carrying that start's caveat:
    /// only a macOS guest comes up in Recovery.
    case recoveryBoot
    /// Restored the guest from the bundle's suspend slot, continuing the session
    /// saved there.
    case restoredSavedState

    /// The route `kind` takes.
    package init(_ kind: VMGuestStartKind) {
        switch kind {
        case .starting(let recovery): self = recovery ? .recoveryBoot : .coldBoot
        case .restoringSavedState: self = .restoredSavedState
        }
    }

    /// Whether this route carries the guest's provisioning options, which
    /// `MacOSGuestProvisioning.macOSStartOptions(bootIntoRecovery:guestOS:provisioning:)`
    /// states only one of the three can.
    package var deliversGuestProvisioning: Bool { self == .coldBoot }
}

/// The Virtualization work each lifecycle operation's body runs.
///
/// Every method runs inside the operation ``VMActivity`` admitted, under its
/// context, and answers where the VM rests. Stop's ACPI press and Force Stop
/// are plain VZ calls, made once ``VMActivity/requestStop(_:)`` and
/// ``VMActivity/forceStop(_:)`` have admitted the session action.
@MainActor
package protocol VirtualizationProviding: Sendable {
    /// Brings the guest up the way `context`'s kind names — a cold boot, a
    /// Recovery boot, or the restore of the bundle's saved state — answering
    /// how it reached the guest.
    ///
    /// `provisioning` is the macOS account a cold boot creates inside the
    /// guest; the other two routes create none and ignore it.
    func start(
        _ instance: VMInstance, _ context: borrowing VMGuestStartContext,
        provisioning: GuestProvisioningCredentials?
    ) async throws -> VMOperationEnding<GuestStartRoute>

    /// Sends the guest the ACPI shutdown request.
    func requestStop(_ instance: VMInstance) async throws

    /// Sends the live session the stop that terminates the guest where it
    /// stands, returning once it is sent: the session delivers its completion
    /// as an event (``VMSessionOperating/stop()``).
    func forceStop(_ instance: VMInstance) throws

    func pause(
        _ instance: VMInstance, _ context: borrowing VMOperationContext
    ) async throws -> VMOperationEnding<Void>

    /// Resumes a live-paused guest from memory.
    func resume(
        _ instance: VMInstance, _ context: borrowing VMOperationContext
    ) async throws -> VMOperationEnding<Void>

    /// Writes the guest's state to the bundle's suspend slot and ends the
    /// session. A write that fails leaves the guest live as it was found.
    func save(
        _ instance: VMInstance, _ context: borrowing VMOperationContext
    ) async throws -> VMOperationEnding<Void>

    /// Captures `snapshot` in `context`'s mode — copies of the bundle's disks,
    /// plus the guest's memory from VZ or cloned from the bundle's suspend
    /// slot, unless the VM is stopped — leaving the VM where it was found.
    ///
    /// Answers the snapshot, of the kind the mode takes, carrying the
    /// ``VMSnapshot/macAddress`` of the configuration the capture wrote.
    func takeSnapshot(
        _ instance: VMInstance, _ context: borrowing VMCaptureContext,
        snapshot: VMSnapshotCaptureRequest
    ) async throws -> VMOperationEnding<VMSnapshot>

    /// Copies a live VM into a clone as a warm capture: `prepare` lays down
    /// the clone's bundle, then one pause writes the guest's memory into
    /// `saveFileURL` — after taking every passthrough accessory off — and runs
    /// `copy`, so the disks and the memory describe one instant. Leaves the
    /// guest as it was found: running stays running, paused stays paused, on
    /// a failure too.
    func copyLive(
        _ instance: VMInstance, _ context: borrowing VMCaptureContext,
        savingStateTo saveFileURL: URL,
        prepare: () async throws -> Void,
        copy: () async throws -> Void
    ) async throws -> VMOperationEnding<Void>

    /// Returns the VM to `context`'s snapshot, discarding whatever session is
    /// live and keeping the snapshot itself.
    ///
    /// The VM lands in the state the snapshot captured: suspended on a warm
    /// snapshot's memory image, stopped on a cold snapshot's disks — and a
    /// revert whose context `resumesAfter` restores that memory image inside
    /// the same operation, a failure there arriving as
    /// ``VirtualizationError/revertResumeFailed(underlying:)`` with the files
    /// already written. `commitConfiguration` receives the plan once the
    /// snapshot's files are staged and before any of them is swapped into the
    /// bundle; a throw there discards the staging and leaves the bundle as it
    /// was.
    func revertToSnapshot(
        _ instance: VMInstance, _ context: borrowing VMRevertContext,
        commitConfiguration: @MainActor (borrowing VMEditPermit, VMSnapshotRestorePlan) throws -> Void
    ) async throws -> VMOperationEnding<Void>
}
