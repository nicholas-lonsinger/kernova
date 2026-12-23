import Foundation
import KernovaCommandModel

/// The one decision every request on a VM goes through: what the catalog
/// offers, what a verb accepts, and what ``VMActivity`` commits.
///
/// Pure: the same request, lifecycle and facts always decide the same way, which
/// is what lets a surface's answer and the commit agree by construction.
package enum VMAdmission {
    /// Something asked of one VM.
    package enum Request: Sendable, Equatable {
        /// Start, resolved from the facts to the bring-up it performs.
        case start(recovery: Bool)
        /// Resume: a hot resume of a live-paused VM, or the restore of a saved
        /// state.
        case resume
        case operation(VMOperationKind)
        case edit(VMEditClasses)
        case sessionAction(VMSessionAction)
        case cancel(VMOperationKind.Family)
        /// Withdraw the restarts owed to the live session's end, sending the
        /// guest nothing (``VMActivity/cancelRestart()``).
        case cancelRestart
        /// Have attachment recovery try the live network device's network now
        /// (``VMActivity/reconnectNetwork()``).
        case reconnectNetwork
        /// Drop the VM from the library.
        case evict
        case affordance(VMAffordance)
    }

    package enum Decision: Equatable {
        case admit
        /// The request asks for what the operation holding the VM is already
        /// producing; await its outcome.
        case join(VMOutcome)
        /// The request carries the guest's files forward and the operation
        /// holding the VM returns it to its Ephemeral baseline first; await
        /// that outcome, then decide the request afresh.
        case wait(VMOutcome)
        case refuse(Refusal)
    }

    package enum Refusal: Equatable, Sendable {
        /// An operation holds the VM, and the request would be admitted once
        /// it ends.
        case busy(VMOperationKind)
        case invalidState
        /// The VM's state takes the request, but not with what the VM is
        /// configured with: only a stopped VM takes `change`.
        case takesStoppedVM(StoppedVMChange)
        case removed
        case identityConflict(VMIdentityConflict)
        /// Another attach already holds the accessory an attach names — the
        /// VM it was reserved for or passed through to.
        case accessoryHeld(by: VMInstance)
        /// This process cannot pass a host USB accessory through to a guest
        /// at all, for the reason the gap names.
        case usbPassthroughUnavailable(USBAccessoryPassthrough.Gap)
        /// The app is terminating, and the request would begin an operation
        /// the termination did not ask for.
        ///
        /// Raised only where the VM would otherwise admit the request, so a
        /// surface reads it as applicable.
        case terminating
        /// Another running copy of Kernova holds the VM's bundle, and the
        /// request would begin an operation on it or write its state files
        /// (``VMAdmission/isRefusedWhileHeldByAnotherCopy(_:lifecycle:)``).
        ///
        /// Raised only where the VM would otherwise admit the request, so a
        /// surface reads it as applicable.
        case heldByAnotherCopy
        /// The bring-up would begin a session that Ephemeral Mode undoes at
        /// its end by reverting to its baseline, and the last read of the
        /// bundle could not read that baseline's settings — so the revert
        /// would fail, leaving the session's changes on the disks.
        case ephemeralBaselineUnreadable
        /// The bring-up would run the guest on a bundle holding a symbolic
        /// link, which the error names.
        case symbolicLinkInBundle(VMBundleItems.SymbolicLinkError)
        /// The live session's graceful stop request is still being sent —
        /// asked of its guest's agents, or pressed as the ACPI button — and
        /// the request acts on that session too: a second stop request would
        /// race it, and a Cancel Restart waits for it to have been sent.
        ///
        /// Raised only where the VM would otherwise admit the request, so a
        /// surface reads it as applicable.
        case stopRequestInFlight
        /// The guest is paused, and what the request asks is carried out by
        /// its agent, which runs nothing until it resumes. Raised by
        /// ``VMCapabilityCatalog`` for Stop Anyway, only where the VM
        /// would otherwise admit it, so a surface reads it as applicable.
        case guestPaused
        /// The VM is configured with no network device, so there is nothing to
        /// reconnect whatever state it is in.
        case noNetworkDevice
        /// The directory at the VM's bundle path is no longer the one the VM
        /// was read from (``VMBundle/isAtItsPath``), and the request would
        /// write into the bundle (``VMAdmission/writesBundle(_:lifecycle:)``).
        ///
        /// Raised only where the VM would otherwise admit the request, so a
        /// surface reads it as applicable.
        case bundleNotAtItsPath

        package static func == (lhs: Refusal, rhs: Refusal) -> Bool {
            switch (lhs, rhs) {
            case (.busy(let l), .busy(let r)): l == r
            case (.takesStoppedVM(let l), .takesStoppedVM(let r)): l == r
            case (.invalidState, .invalidState), (.removed, .removed),
                (.terminating, .terminating),
                (.heldByAnotherCopy, .heldByAnotherCopy),
                (.ephemeralBaselineUnreadable, .ephemeralBaselineUnreadable),
                (.stopRequestInFlight, .stopRequestInFlight), (.guestPaused, .guestPaused),
                (.noNetworkDevice, .noNetworkDevice),
                (.bundleNotAtItsPath, .bundleNotAtItsPath):
                true
            case (.identityConflict(let l), .identityConflict(let r)):
                l.other === r.other && l.reason == r.reason && l.asks == r.asks
            case (.accessoryHeld(let l), .accessoryHeld(let r)):
                l === r
            case (.usbPassthroughUnavailable(let l), .usbPassthroughUnavailable(let r)):
                l == r
            case (.symbolicLinkInBundle(let l), .symbolicLinkInBundle(let r)):
                l == r
            default: false
            }
        }
    }

    /// Whether the request is being offered on a surface or committed.
    ///
    /// They differ only for Start and Resume: a VM holding a saved state is
    /// offered Resume rather than Start, and a request that would join a
    /// bring-up is committed, never offered.
    package enum Posture: Sendable, Equatable {
        case offer
        case commit
    }

    /// The VM's own facts, and the library's, that a decision reads besides its
    /// lifecycle.
    struct Facts {
        var hasSaveFile: Bool
        var hasSnapshots: Bool
        var guestOS: VMGuestOS
        var networkEnabled: Bool
        /// The saved state, if any, restores after the network device moves to
        /// another network of its mode
        /// (``VMConfiguration/savedStateSurvivesMembershipMove``).
        var savedStateSurvivesMembershipMove = false
        /// The session reaches its guest's agents (``VMInstance/reachesGuestAgent``): what an installer disk
        /// is for.
        var reachesGuestAgent: Bool
        var hasPendingGuestSetup: Bool
        /// What keeps this process from passing a host USB accessory through
        /// to a guest, or `nil` when nothing does.
        var usbPassthroughGap: USBAccessoryPassthrough.Gap?
        /// The guest can write to a disk outside its bundle — an external
        /// storage disk or removable media not marked read-only
        /// (``VMConfiguration/writesOutsideBundle``).
        var writesOutsideBundle: Bool
        /// The VM claiming the identity (``VMInstance/claimsIdentity``) that
        /// bringing this one up would duplicate — supplied only when deciding
        /// a bring-up.
        var identityConflict: VMIdentityConflict?
        /// The VM is in Ephemeral Mode and the last read of its bundle could
        /// not read its baseline snapshot's settings
        /// (``VMInstance/ephemeralBaselineIsUnreadable``) — supplied only to
        /// the commit of a bring-up that has just re-read the bundle, so an
        /// offer of Start stands and the click is what explains the refusal.
        var ephemeralBaselineUnreadable = false
        /// The first symbolic link in the VM's bundle
        /// (``VMInstance/bundleSymbolicLink``) — supplied only to the commit
        /// of a bring-up that runs the guest, so walking the bundle costs
        /// nothing an offer reads.
        var bundleSymbolicLink: VMBundleItems.SymbolicLinkError?
        /// The VM holding the accessory an attach names — supplied only when
        /// deciding an attach (``VMAccessoryHolders/holder(of:)``).
        var accessoryHolder: VMInstance?
        /// The app's termination has begun.
        var terminating: Bool
        /// Another running copy of Kernova holds the bundle of this VM, which
        /// is at rest here.
        var heldByAnotherCopy: Bool
        /// The directory at the VM's bundle path is no longer the one it was
        /// read from (``VMBundle/isAtItsPath``) — supplied only to a commit,
        /// so an offer reads no file system.
        var bundleNotAtItsPath = false
    }

    // MARK: - Decide

    static func decide(
        _ request: Request, origin: VMRequestOrigin = .newWork, posture: Posture,
        lifecycle: VMLifecycle, facts: Facts
    ) -> Decision {
        let decision = decideOnTheVM(request, posture: posture, lifecycle: lifecycle, facts: facts)
        guard decision == .admit else { return decision }
        if facts.terminating, beginsOperation(request, lifecycle: lifecycle), !origin.exempts(request) {
            return .refuse(.terminating)
        }
        if facts.heldByAnotherCopy, isRefusedWhileHeldByAnotherCopy(request, lifecycle: lifecycle) {
            return .refuse(.heldByAnotherCopy)
        }
        if lifecycle.session?.stopRequestInFlight == true,
            request == .sessionAction(.requestStop) || request == .cancelRestart
        {
            return .refuse(.stopRequestInFlight)
        }
        if facts.bundleNotAtItsPath, writesBundle(request, lifecycle: lifecycle) {
            return .refuse(.bundleNotAtItsPath)
        }
        return decision
    }

    /// Whether admitting `request` on a VM whose lifecycle is `lifecycle` can
    /// write into the VM's bundle: everything but asking a live guest to
    /// stop, pausing it, resuming it from a pause, force-stopping it,
    /// cancelling an operation or a restart, reconnecting its network,
    /// dropping the VM from the library, and every affordance but the guest-agent installer disk, whose
    /// mount writes the configuration and a copy of the disk into the bundle.
    /// An affordance that records a preference, as a pop out does, records it
    /// through an edit of its own, decided apart.
    static func writesBundle(_ request: Request, lifecycle: VMLifecycle) -> Bool {
        switch request {
        case .start, .edit:
            return true
        case .affordance(let affordance):
            switch affordance {
            case .guestAgentDisk: return true
            case .inspect, .display, .externalDisplay, .detachedDisplay, .clipboard, .guestAgentStatus:
                return false
            }
        case .resume:
            return lifecycle.sessionID == nil
        case .operation(let kind):
            if case .pausing = kind { return false }
            if case .resuming = kind { return false }
            if case .forceStopping = kind { return false }
            return true
        case .sessionAction, .cancel, .cancelRestart, .reconnectNetwork, .evict:
            return false
        }
    }

    /// Whether another copy of Kernova holding the bundle refuses `request` on
    /// a VM whose lifecycle is `lifecycle`: anything admitted on a VM at rest
    /// that begins an operation or writes its state files — the two ways this
    /// copy would write a bundle the other copy holds.
    static func isRefusedWhileHeldByAnotherCopy(
        _ request: Request, lifecycle: VMLifecycle
    ) -> Bool {
        guard lifecycle.isAtRest else { return false }
        if case .edit = request { return true }
        return beginsOperation(request, lifecycle: lifecycle)
    }

    /// Whether admitting `request` on a VM whose lifecycle is `lifecycle`
    /// commits an operation: a Start, a Resume or an operation, and a hot-plug
    /// edit that owes a live session the media reconcile
    /// (``owesMediaReconcile(_:)``).
    ///
    /// A session action is not one: it is how a user interrupts a guest, and
    /// the Force Stop it may commit is one a quit waits out.
    static func beginsOperation(_ request: Request, lifecycle: VMLifecycle) -> Bool {
        switch request {
        case .start, .resume, .operation:
            return true
        case .edit(let classes):
            return !classes.isDisjoint(with: [.hotPlugMedia, .removableMediaRemoval])
                && owesMediaReconcile(lifecycle)
        case .affordance(.guestAgentDisk):
            return owesMediaReconcile(lifecycle)
        case .sessionAction, .cancel, .cancelRestart, .reconnectNetwork, .evict, .affordance:
            return false
        }
    }

    /// Whether a removable-media change on a VM whose lifecycle is
    /// `lifecycle` owes a reconcile operation of its own — run at once on a
    /// settled VM, and once the operation holding it ends otherwise: the VM
    /// has a session in memory, and no reconcile already holding it carries
    /// the change.
    static func owesMediaReconcile(_ lifecycle: VMLifecycle) -> Bool {
        guard lifecycle.sessionID != nil else { return false }
        guard let holder = lifecycle.holder else { return true }
        return !joins(.operation(.reconcilingMedia), holder)
    }

    /// How the VM's own lifecycle and facts answer `request`, before the
    /// app's termination or another copy's hold refuses new work.
    private static func decideOnTheVM(
        _ request: Request, posture: Posture, lifecycle: VMLifecycle, facts: Facts
    ) -> Decision {
        if case .affordance(let affordance) = request {
            return decideAffordance(affordance, lifecycle: lifecycle, facts: facts, posture: posture)
        }
        guard let operation = lifecycle.operation, let holder = lifecycle.holder else {
            return decideSettled(
                request, posture: posture, settled: lifecycle.standingSettled, lifecycle: lifecycle,
                facts: facts)
        }
        return decideDuring(
            operation, holder: holder, request, posture: posture, lifecycle: lifecycle, facts: facts)
    }

    /// Cancel Restart is taken while a restart is owed to the live session,
    /// whatever operation holds the VM — withdrawing one touches neither —
    /// and refused as busy while Kernova is ending that session itself: a
    /// Force Stop's termination, or the operation's own stop.
    private static func decideCancelRestart(
        restartPending: Bool, stopPendingUnder holder: VMOperationKind?
    ) -> Decision {
        guard restartPending else { return .refuse(.invalidState) }
        guard let holder else { return .admit }
        return .refuse(.busy(holder))
    }

    /// What a Start performs.
    enum StartWork: Sendable, Equatable {
        case guestStart(VMGuestStartKind)
        /// The guest setup the VM still owes, which chains the boot itself.
        case setup(GuestSetupKind)

        var operationKind: VMOperationKind {
            switch self {
            case .guestStart(let kind): .bringUp(.guestStart(kind))
            case .setup(let kind): .bringUp(.settingUp(kind))
            }
        }
    }

    /// What a Resume performs.
    enum ResumeWork: Sendable, Equatable {
        /// A hot resume of a live-paused guest.
        case hot
        /// The restore of the bundle's saved state.
        case restore

        var operationKind: VMOperationKind {
            switch self {
            case .hot: .resuming
            case .restore: .bringUp(.guestStart(.restoringSavedState))
            }
        }
    }

    /// What Start performs on a VM with `facts`.
    ///
    /// Resolved from the facts alone, and the operation's own row then judges
    /// the VM's state: Start in Recovery is always a Recovery boot, so a VM
    /// that cannot take one refuses it rather than starting some other way.
    static func startWork(recovery: Bool, facts: Facts) -> StartWork {
        if recovery { return .guestStart(.starting(recovery: true)) }
        if facts.hasSaveFile { return .guestStart(.restoringSavedState) }
        if facts.hasPendingGuestSetup {
            return .setup(facts.guestOS == .macOS ? .macOSInstall : .linuxImageDownload)
        }
        return .guestStart(.starting(recovery: false))
    }

    /// What Resume performs on a VM settled at `settled` — `nil` while an
    /// operation holds it: a hot resume only of a live-paused guest, and
    /// otherwise the restore, whose row judges whether there is a saved state
    /// to restore.
    static func resumeWork(_ settled: VMLifecycle.Settled?) -> ResumeWork {
        settled == .live(.paused) ? .hot : .restore
    }

    /// The operation a Start, Resume or operation request performs on a VM
    /// settled at `settled` — `nil` while an operation holds it — or `nil`
    /// when it names none.
    static func operationKind(
        for request: Request, settled: VMLifecycle.Settled?, facts: Facts
    ) -> VMOperationKind? {
        switch request {
        case .start(let recovery):
            return startWork(recovery: recovery, facts: facts).operationKind
        case .resume:
            return resumeWork(settled).operationKind
        case .operation(let kind):
            return kind
        case .edit, .sessionAction, .cancel, .cancelRestart, .reconnectNetwork, .evict, .affordance:
            return nil
        }
    }

    /// The bring-up ``operationKind(for:settled:facts:)`` names, or `nil`
    /// when the request performs none — a hot resume among them.
    static func bringUpKind(
        for request: Request, settled: VMLifecycle.Settled?, facts: Facts
    ) -> VMBringUpKind? {
        guard case .bringUp(let kind)? = operationKind(for: request, settled: settled, facts: facts)
        else { return nil }
        return kind
    }

    /// How a capture taken from a VM settled at `settled` right now is made,
    /// or `nil` when it admits none.
    ///
    /// A capture with no memory is taken only from a VM resting stopped: one
    /// never booted holds disks with no installed guest.
    static func captureMode(settled: VMLifecycle.Settled, facts: Facts) -> VMCaptureMode? {
        switch settled {
        case .live: return .live
        case .removed: return nil
        case .rests(let rest):
            if facts.hasSaveFile { return .suspended }
            return rest == .stopped ? .stopped : nil
        }
    }

    /// The mode a capture is offered in: ``captureMode(settled:facts:)`` over
    /// the VM's settled basis (``VMLifecycle/settledBasis(slotOnDisk:)``) — so
    /// an operation in flight dims Take Snapshot rather than hiding it.
    static func settledCaptureMode(lifecycle: VMLifecycle, facts: Facts) -> VMCaptureMode? {
        captureMode(settled: lifecycle.settledBasis(slotOnDisk: facts.hasSaveFile), facts: facts)
    }

    /// How a clone's copy taken from a VM settled at `settled` right now is
    /// made, or `nil` when it admits none: from disks alone at any rest with
    /// no saved state — a never-booted VM included — and otherwise
    /// as a capture is (``captureMode(settled:facts:)``).
    static func cloneMode(settled: VMLifecycle.Settled, facts: Facts) -> VMCaptureMode? {
        if case .rests = settled, !facts.hasSaveFile { return .stopped }
        return captureMode(settled: settled, facts: facts)
    }

    /// The mode a clone is offered in, over the VM's settled basis as
    /// ``settledCaptureMode(lifecycle:facts:)`` reads it — so an operation in
    /// flight dims Clone rather than hiding it.
    static func settledCloneMode(lifecycle: VMLifecycle, facts: Facts) -> VMCaptureMode? {
        cloneMode(settled: lifecycle.settledBasis(slotOnDisk: facts.hasSaveFile), facts: facts)
    }

    /// The edit classes a VM settled at `settled` admits.
    ///
    /// A share swap is admitted only by a running guest whose shares ride one
    /// device: it is the only state with a device to swap on that was measured
    /// taking one (docs/research/2026-09-30-live-share-edits-reach-a-running-macos-guest.md).
    static func editClasses(settledAt settled: VMLifecycle.Settled, facts: Facts) -> VMEditClasses {
        switch settled {
        case .rests:
            let atRest = VMEditClasses.all.subtracting(.liveShares)
            guard facts.hasSaveFile else { return atRest }
            var pinned = atRest.subtracting([.machineKeys, .hotPlugMedia, .networkAttachment])
            if !facts.savedStateSurvivesMembershipMove { pinned.remove(.networkMembership) }
            return pinned
        case .live(let guest):
            var classes = VMEditClasses.all.subtracting([
                .machineKeys, .networkAttachment, .networkMembership, .liveShares,
            ])
            if facts.networkEnabled { classes.formUnion([.networkAttachment, .networkMembership]) }
            if guest == .executing, facts.guestOS.sharesDirectoriesThroughOneDevice {
                classes.insert(.liveShares)
            }
            return classes
        case .removed:
            return []
        }
    }

    // MARK: - Settled

    /// One exhaustive answer per request on a VM settled at `settled`, whose
    /// lifecycle is `lifecycle` — read for what a settled state does not
    /// carry: the work owed to it, and an affordance's own reading.
    private static func decideSettled(
        _ request: Request, posture: Posture, settled: VMLifecycle.Settled, lifecycle: VMLifecycle,
        facts: Facts
    ) -> Decision {
        if settled == .removed { return .refuse(.removed) }
        switch request {
        case .start, .resume, .operation:
            guard let kind = operationKind(for: request, settled: settled, facts: facts) else {
                return .refuse(.invalidState)
            }
            // A VM holding a saved state is offered Resume, not Start.
            if case .start = request, kind == .bringUp(.guestStart(.restoringSavedState)), posture == .offer {
                return .refuse(.invalidState)
            }
            return decideSettledOperation(kind, settled: settled, facts: facts)
        case .edit(let classes):
            // A pairing rule is a preference about which accessory to pass
            // through, so only a process that cannot pass one through at all
            // has nothing to edit.
            if classes.contains(.pairingRules), let gap = facts.usbPassthroughGap {
                return .refuse(.usbPassthroughUnavailable(gap))
            }
            guard editClasses(settledAt: settled, facts: facts).isSuperset(of: classes) else {
                return .refuse(.invalidState)
            }
            return .admit
        case .sessionAction:
            return settled.isLive ? .admit : .refuse(.invalidState)
        case .cancel:
            return .refuse(.invalidState)
        case .cancelRestart:
            return decideCancelRestart(restartPending: lifecycle.restartPending, stopPendingUnder: nil)
        case .reconnectNetwork:
            guard facts.networkEnabled else { return .refuse(.noNetworkDevice) }
            return settled == .live(.executing) ? .admit : .refuse(.invalidState)
        case .evict:
            return settled.isAtRest ? .admit : .refuse(.invalidState)
        case .affordance(let affordance):
            return decideAffordance(affordance, lifecycle: lifecycle, facts: facts, posture: posture)
        }
    }

    private static func decideSettledOperation(
        _ kind: VMOperationKind, settled: VMLifecycle.Settled, facts: Facts
    ) -> Decision {
        let atRest = settled.isAtRest
        let live = settled.isLive
        let slot = atRest && facts.hasSaveFile
        let admitted: Bool
        switch kind {
        case .bringUp(.guestStart(.starting(let recovery))):
            admitted =
                atRest && !facts.hasSaveFile && !facts.hasPendingGuestSetup
                && (!recovery || (settled == .rests(.stopped) && facts.guestOS == .macOS))
        case .bringUp(.guestStart(.restoringSavedState)):
            admitted = slot
        case .bringUp(.settingUp):
            admitted = atRest && !facts.hasSaveFile && facts.hasPendingGuestSetup
        case .bringUp(.reverting):
            admitted = facts.hasSnapshots
        case .pausing:
            admitted = settled == .live(.executing)
        case .resuming:
            admitted = settled == .live(.paused)
        case .saving, .reconcilingMedia, .forceStopping:
            admitted = live
        case .capturingSnapshot(let mode):
            admitted = captureMode(settled: settled, facts: facts) == mode
        case .deletingSnapshot:
            admitted = true
        case .attachingUSB, .detachingUSB:
            if let gap = facts.usbPassthroughGap { return .refuse(.usbPassthroughUnavailable(gap)) }
            admitted = live
        case .discardingSavedState:
            admitted = slot
        case .deleting:
            admitted = atRest
        case .creatingStorageDisk, .removingStorageDisk:
            admitted = editClasses(settledAt: settled, facts: facts).contains(.machineKeys)
        case .creatingRemovableMedia:
            admitted = editClasses(settledAt: settled, facts: facts).contains(.hotPlugMedia)
        case .copyingOut(let mode):
            admitted = cloneMode(settled: settled, facts: facts) == mode
        }
        guard admitted else { return .refuse(.invalidState) }
        if let change = outsideBundleRule(kind, facts: facts) {
            return .refuse(.takesStoppedVM(change))
        }
        if case .bringUp(let bringUp) = kind, bringUp.runsGuest, let link = facts.bundleSymbolicLink {
            return .refuse(.symbolicLinkInBundle(link))
        }
        if case .bringUp(let bringUp) = kind, bringUp.beginsSessionFromRest,
            facts.ephemeralBaselineUnreadable
        {
            return .refuse(.ephemeralBaselineUnreadable)
        }
        if case .bringUp(let bringUp) = kind, bringUp.runsGuest {
            return identityChecked(facts)
        }
        if case .attachingUSB = kind, let holder = facts.accessoryHolder {
            return .refuse(.accessoryHeld(by: holder))
        }
        return .admit
    }

    /// The rule `kind` breaks on a VM with `facts`, or `nil` when it breaks
    /// none: a capture of a live or suspended VM carries its memory, and only
    /// the bundle's own disks are copied, so while the guest can write a disk
    /// outside the bundle that memory would resume over the disk as written
    /// since.
    private static func outsideBundleRule(
        _ kind: VMOperationKind, facts: Facts
    ) -> StoppedVMChange? {
        guard facts.writesOutsideBundle else { return nil }
        return switch kind {
        case .capturingSnapshot(let mode) where mode != .stopped: .snapshotWritingOutsideBundle
        case .copyingOut(let mode) where mode != .stopped: .cloneWritingOutsideBundle
        default: nil
        }
    }

    private static func identityChecked(_ facts: Facts) -> Decision {
        guard let conflict = facts.identityConflict else { return .admit }
        return .refuse(.identityConflict(conflict))
    }

    // MARK: - During an Operation

    /// One answer per request while `operation` holds the VM, as `holder` —
    /// its kind, or a Force Stop's (``VMLifecycle/holder``) — declares.
    private static func decideDuring(
        _ operation: VMOperation, holder: VMOperationKind, _ request: Request, posture: Posture,
        lifecycle: VMLifecycle, facts: Facts
    ) -> Decision {
        let basis = lifecycle.settledBasis(slotOnDisk: facts.hasSaveFile)
        // A session a Force Stop is terminating is held as `.forceStopping`: a
        // second Force Stop joins the first — offered, it reads as busy, like
        // every join — and the rest is answered as that kind declares.
        if let stopping = lifecycle.pendingForceStop, request == .sessionAction(.forceStop) {
            return posture == .commit ? .join(stopping) : .refuse(.busy(.forceStopping))
        }
        let declaration = holder.declaration
        if posture == .commit, joins(request, holder) {
            return .join(operation.outcome)
        }
        if posture == .commit, operation.restoresEphemeralBaseline,
            operationKind(for: request, settled: basis, facts: facts)?.carriesGuestFilesForward == true
        {
            return .wait(operation.outcome)
        }
        switch request {
        case .cancel(let family):
            if holder.belongs(to: family) { return .admit }
        case .edit(let classes):
            // A tolerated edit still answers to every settled rule — a process
            // without USB passthrough among them.
            if tolerated(declaration.edits, from: basis, facts: facts).isSuperset(of: classes) {
                return decideSettled(
                    request, posture: posture, settled: basis, lifecycle: lifecycle, facts: facts)
            }
        case .sessionAction(let action):
            if lifecycle.sessionID != nil, declaration.toleratedSessionActions.contains(action) {
                return .admit
            }
        case .cancelRestart:
            return decideCancelRestart(
                restartPending: lifecycle.restartPending,
                stopPendingUnder: lifecycle.pendingStop != nil ? holder : nil)
        case .reconnectNetwork:
            // Recovery acts while the guest runs, whatever holds the VM.
            if lifecycle.guestRuns {
                return decideSettled(
                    request, posture: posture, settled: .live(.executing), lifecycle: lifecycle, facts: facts)
            }
        case .start, .resume, .operation, .evict, .affordance:
            break
        }
        return classified(
            request, posture: posture, against: basis, lifecycle: lifecycle, facts: facts, busy: holder)
    }

    /// What the VM would answer once the operation holding it ends, settled
    /// at `basis`: a request it would take is busy with `holder`, and one it
    /// would refuse anyway is refused for the same reason.
    private static func classified(
        _ request: Request, posture: Posture, against basis: VMLifecycle.Settled, lifecycle: VMLifecycle,
        facts: Facts, busy holder: VMOperationKind
    ) -> Decision {
        var settledFacts = facts
        settledFacts.identityConflict = nil
        settledFacts.ephemeralBaselineUnreadable = false
        settledFacts.bundleSymbolicLink = nil
        switch decideSettled(
            request, posture: posture, settled: basis, lifecycle: lifecycle, facts: settledFacts)
        {
        case .admit, .join, .wait:
            return .refuse(.busy(holder))
        case .refuse(let refusal):
            return .refuse(refusal)
        }
    }

    /// Whether committing `request` during an operation `holder` answers for
    /// joins it — the one statement of the join rule.
    private static func joins(_ request: Request, _ holder: VMOperationKind) -> Bool {
        guard let join = join(for: request) else { return false }
        return holder.declaration.joinedBy.contains(join)
    }

    private static func join(for request: Request) -> VMOperationDeclaration.Join? {
        switch request {
        case .start(recovery: false): .start
        case .resume: .resume
        case .operation(.reconcilingMedia): .reconcile
        default: nil
        }
    }

    private static func tolerated(
        _ edits: VMOperationDeclaration.Edits, from basis: VMLifecycle.Settled,
        facts: Facts
    ) -> VMEditClasses {
        let base = editClasses(settledAt: basis, facts: facts)
        switch edits {
        case .only(let classes): return base.intersection(classes)
        case .baseExcept(let excluded): return base.subtracting(excluded)
        }
    }

    // MARK: - Affordances

    /// Affordances read what holds for the VM now rather than taking
    /// admission — whatever operation holds it, so none is ever busy: the
    /// display while one is shown; opening a display window while a session's
    /// display is; acting on a display that is already out of the main window
    /// while the VM is in the library; the clipboard while the guest runs; the
    /// agents' status while the session reaches them; and the installer disk
    /// as the hot-plug edit it is, on such a session.
    ///
    /// The display and opening a window for it read whether a display is shown
    /// (``VMLifecycle/hasActiveDisplay``): what they act on is that display.
    private static func decideAffordance(
        _ affordance: VMAffordance, lifecycle: VMLifecycle, facts: Facts, posture: Posture
    ) -> Decision {
        if lifecycle.settled == .removed { return .refuse(.removed) }
        let hasSession = lifecycle.sessionID != nil
        let admitted: Bool
        switch affordance {
        case .inspect:
            admitted = true
        case .display:
            admitted = lifecycle.hasActiveDisplay
        case .externalDisplay:
            admitted = hasSession && lifecycle.hasActiveDisplay
        case .detachedDisplay:
            // The display is already out of the main window: acting on it asks
            // nothing of a VM that cannot host one.
            admitted = true
        case .clipboard:
            // A paused guest answers nothing until it resumes.
            admitted = lifecycle.guestRuns
        case .guestAgentStatus:
            admitted = hasSession && facts.reachesGuestAgent
        case .guestAgentDisk:
            guard hasSession, facts.reachesGuestAgent else { return .refuse(.invalidState) }
            return decideOnTheVM(
                .edit(.hotPlugMedia), posture: posture, lifecycle: lifecycle, facts: facts)
        }
        return admitted ? .admit : .refuse(.invalidState)
    }
}

/// Whose request admission is deciding, as the termination reads it.
///
/// Each exempt origin names the one request it exempts, and
/// ``exempts(_:)`` holds that pairing: any other request made under it is
/// decided as new work, so no caller can carry an exemption onto a request
/// it was not made for.
package enum VMRequestOrigin: Sendable, Equatable {
    /// A person's verb, or work the app starts on its own — refused an
    /// operation once the termination has begun.
    case newWork
    /// The save pass's suspend of a VM settled live.
    case terminationSave
    /// The baseline revert an Ephemeral Mode VM owes each session that ends,
    /// which a quit waits out rather than refuses — so a guest that powers off
    /// during one never rests on the disks the mode discards.
    case sessionEndRevert
    /// The reconcile a removable-media edit admitted before the termination
    /// owes a live session, which a quit waits out rather than refuses — so
    /// the save that follows never pins a device list the configuration has
    /// left.
    case mediaEditReconcile

    /// Whether this origin exempts `request` from the termination's refusal.
    func exempts(_ request: VMAdmission.Request) -> Bool {
        switch self {
        case .newWork:
            return false
        case .terminationSave:
            return request == .operation(.saving)
        case .sessionEndRevert:
            guard case .operation(.bringUp(.reverting)) = request else { return false }
            return true
        case .mediaEditReconcile:
            return request == .operation(.reconcilingMedia)
        }
    }
}

/// A request that reads what a VM presents rather than moving it.
package enum VMAffordance: Sendable, Equatable {
    /// Info, the address, the snapshot list, reveal, Show in Finder.
    case inspect
    /// Open the display, or toggle the settings pane over it.
    case display
    /// Open a display window: pop out, or go fullscreen from a display with
    /// no window.
    case externalDisplay
    /// Act on a display that is not inline: pop it back in, or take its window
    /// in or out of fullscreen.
    case detachedDisplay
    /// Copy one clipboard to the other: a guest whose agent carries the
    /// clipboard, running.
    case clipboard
    /// Show the guest agent's status for a session that reaches its agents.
    case guestAgentStatus
    /// Attach or eject the guest-agent installer disk.
    case guestAgentDisk
}

/// A request ``VMActivity`` refused, and why.
struct VMAdmissionRefusal: Error, Equatable {
    let refusal: VMAdmission.Refusal
}

extension VMAdmission.Refusal {
    /// Why the VM refused the request, in words for the log.
    @MainActor var logDescription: String {
        switch self {
        case .busy(let kind): "an operation holds it (\(kind))"
        case .invalidState: "its state does not take the request"
        case .takesStoppedVM: "only a stopped virtual machine takes the change"
        case .removed: "it is no longer in the library"
        case .identityConflict(let conflict): conflict.localizedDescription
        case .accessoryHeld(let holder): "the USB accessory is in use by '\(holder.name)'"
        case .usbPassthroughUnavailable(let gap): gap.refusal.message(in: .log)
        case .terminating: "Kernova is quitting"
        case .heldByAnotherCopy: "another copy of Kernova holds its bundle"
        case .ephemeralBaselineUnreadable: "its Ephemeral Mode baseline's settings can't be read"
        case .symbolicLinkInBundle: "its bundle holds a symbolic link"
        case .stopRequestInFlight: "a request to shut its guest down is still being sent"
        case .guestPaused: "its guest is paused"
        case .noNetworkDevice: "it has no network device"
        case .bundleNotAtItsPath: "the bundle it was read from is no longer at its path"
        }
    }
}

/// A request that carries the guest's files forward met the VM returning to
/// its Ephemeral baseline (``VMAdmission/Decision/wait(_:)``): it is decided
/// afresh once `restoration` lands
/// (``VMActivity/attemptWaitingOutRestorations(_:resolving:_:)``).
struct VMAwaitsRestoration: Error {
    let restoration: VMOutcome
}

/// A request that waited for its VM's return to the Ephemeral baseline, which
/// failed — so the request did not run on what the return was to discard.
struct VMRestorationFailed: LocalizedError {
    let vmName: String
    let baselineName: String?
    let underlying: any Error

    var errorDescription: String? {
        let baseline = baselineName.map { " \u{201C}\($0)\u{201D}" } ?? ""
        return "\u{201C}\(vmName)\u{201D} could not be returned to its Ephemeral baseline"
            + "\(baseline), so nothing ran on it. \(underlying.localizedDescription)"
    }
}

/// What a VM's library contributes to its admission facts, and the other VMs
/// in it.
@MainActor
protocol VMAdmissionPeers: VMInstanceRoster {
    /// What keeps this process from passing a host USB accessory through to a
    /// guest, or `nil` when nothing does.
    var usbPassthroughGap: USBAccessoryPassthrough.Gap? { get }

    /// Whether the app's termination has begun.
    var isTerminating: Bool { get }

    /// Which VM holds each USB accessory passed through to a guest.
    var accessoryHolders: VMAccessoryHolders { get }

    /// The VM claiming the identity (``VMInstance/claimsIdentity``) that
    /// bringing `instance` up under `configuration` would duplicate, unless
    /// `override` waives it.
    func identityConflict(
        for instance: VMInstance, bringingUp configuration: VMConfiguration,
        override: VMIdentityOverride
    ) -> VMIdentityConflict?
}
