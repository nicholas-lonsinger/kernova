import Foundation
import KernovaAgentHost
import KernovaCommandModel

/// One thing a VM can be asked to do — every wire verb, plus the GUI-only
/// affordances that carry a predicate of their own.
///
/// A case per *distinct* predicate. The ⌥-alternates (Clone with the opposite
/// machine-ID choice, Delete Immediately) share their primary's exactly, so
/// they get none: a second case would be a second thing to keep in step.
///
/// Declaration order is the order ``VMCommandCore/allowedVerbs(for:)`` reports,
/// which a refusal reads out to the user as "What it accepts now" — so moving a
/// case rewrites a sentence.
package enum VMCapability: CaseIterable, Hashable {
    case info
    case ipAddress
    case snapshots
    case start
    case startInRecovery
    case cancelGuestSetup
    case stop
    case restart
    /// Withdraw the restarts owed to the live session's end, sending the
    /// guest nothing (``VMCommandCore/cancelRestart(_:consent:)``).
    case cancelRestart
    /// Try the running guest's network again
    /// (``VMCommandCore/reconnectNetwork(_:)``).
    case reconnectNetwork
    /// Terminate the guest — Force Stop, and the stop half of Force Restart,
    /// which is offered wherever Force Stop is.
    case forceStop
    /// Shut the guest down without waiting for apps — Stop Anyway, and the
    /// stop half of Restart Anyway, which is offered wherever Stop Anyway is:
    /// named only where the guest's agents offer it, admitted as Stop is, and
    /// refused ``VMAdmission/Refusal/guestPaused`` while the guest is paused.
    case stopAnyway
    case discardSavedState
    case pause
    case resume
    case suspend
    case open
    case reveal
    case takeSnapshot
    case revertToSnapshot
    case deleteSnapshot
    case renameSnapshot
    case setSnapshotNotes
    case editStorageDisks
    /// Write a new disk image into the bundle and add it to the storage disks.
    case createStorageDisk
    /// Drop a storage disk's entry and move the file behind it to the Trash —
    /// unless another VM still references the file, which keeps it.
    case trashStorageDisk
    case editRemovableMedia
    /// Drop the removable medium a bring-up failed on — wider than
    /// ``editRemovableMedia``: a saved state restores across a removal, so a
    /// suspended VM takes one. Reached only from that failure's recovery.
    case removeRemovableMedia
    /// Write a new disk image where the user chose and attach it as
    /// removable media.
    case createRemovableMedia
    /// Change the shares a VM's guest boots with.
    case editSharedDirectories
    /// Swap the share a running guest's one directory-sharing device carries.
    case editLiveSharedDirectories
    case editUSBAccessories
    case forgetUSBPairing
    case editConfiguration
    case editLiveConfiguration
    case switchNetworkMode
    /// Move the network device between its mode's common network and a
    /// network of its own — which a saved state of some modes restores across.
    case switchNetworkMembership
    /// Write a configuration key that says how the host presents the VM
    /// (``VMConfigurationKeyGate/presentation``).
    case editPresentation
    case clone
    case rename
    /// Put a library tag on the VM or take it off.
    case editTags
    case delete
    case showInFinder
    /// Pop the display out of the main window or back in.
    ///
    /// Opening a window needs a session showing a display; popping in from a
    /// window or headless needs none, so it is available in every state a VM
    /// can be in the library (``VMAffordance/detachedDisplay``).
    case togglePopOut
    /// Enter fullscreen, or leave it; decided as ``togglePopOut`` is.
    case toggleFullscreen
    /// Copy the guest's clipboard to the Mac's: named only while the VM's
    /// settings and guest agent leave no ``ClipboardCommandsGap``.
    case copyGuestClipboardToMac
    /// Copy the Mac's clipboard to the guest's, named as
    /// ``copyGuestClipboardToMac`` is.
    case copyMacClipboardToGuest
    case showGuestAgentStatus
    case toggleGuestAgentDisk
    case toggleSettingsPane

    /// The wire verb this capability performs, or `nil` for an affordance only
    /// the GUI offers.
    ///
    /// Not injective: the graceful stop, the forceful one, the one that does
    /// not wait for apps and the suspended discard are one verb on the wire and
    /// four differently-gated commands in the UI.
    var verb: VMVerb? {
        switch self {
        case .info: .info
        case .ipAddress: .ipAddress
        case .snapshots: .snapshots
        case .start: .start
        case .cancelGuestSetup: .cancelGuestSetup
        case .stop, .forceStop, .stopAnyway, .discardSavedState: .stop
        case .restart: .restart
        case .cancelRestart: .cancelRestart
        case .reconnectNetwork: .reconnectNetwork
        case .pause: .pause
        case .resume: .resume
        case .suspend: .suspend
        case .open: .open
        case .reveal: .reveal
        case .takeSnapshot: .takeSnapshot
        case .revertToSnapshot: .revertToSnapshot
        case .deleteSnapshot: .deleteSnapshot
        case .renameSnapshot: .renameSnapshot
        case .setSnapshotNotes: .setSnapshotNotes
        case .editStorageDisks, .createStorageDisk, .trashStorageDisk: .editStorageDisk
        case .editRemovableMedia, .createRemovableMedia: .editRemovableMedia
        case .editSharedDirectories, .editLiveSharedDirectories: .editSharedDirectory
        case .editUSBAccessories: .editUSBAccessory
        case .forgetUSBPairing: .forgetUSBPairing
        case .editConfiguration, .editLiveConfiguration, .switchNetworkMode,
            .switchNetworkMembership, .editPresentation:
            .setConfiguration
        case .clone: .clone
        case .rename: .rename
        case .delete: .delete
        case .showInFinder: .showInFinder
        case .toggleGuestAgentDisk: .guestAgentDisk
        case .startInRecovery, .removeRemovableMedia, .togglePopOut, .toggleFullscreen,
            .copyGuestClipboardToMac, .copyMacClipboardToGuest, .showGuestAgentStatus, .toggleSettingsPane,
            .editTags:
            nil
        }
    }

    /// What a write this capability makes to the VM's state files touches —
    /// the classes its permit is minted for — or `nil` for a capability that
    /// is not an edit.
    ///
    /// The guest-agent disk is decided as an affordance, and writes as the
    /// hot-plug edit it is.
    var editClasses: VMEditClasses? {
        switch self {
        case .renameSnapshot, .setSnapshotNotes: .snapshotMetadata
        case .editStorageDisks, .editSharedDirectories, .editConfiguration: .machineKeys
        case .editRemovableMedia, .toggleGuestAgentDisk: .hotPlugMedia
        case .removeRemovableMedia: .removableMediaRemoval
        case .forgetUSBPairing: .pairingRules
        case .editLiveConfiguration: .liveKeys
        case .switchNetworkMode: .networkAttachment
        case .switchNetworkMembership: .networkMembership
        case .editLiveSharedDirectories: .liveShares
        case .rename: .rename
        case .editTags, .editPresentation: .hostPresentation
        case .info, .ipAddress, .snapshots, .start, .startInRecovery, .cancelGuestSetup, .stop,
            .restart, .cancelRestart, .reconnectNetwork, .forceStop, .stopAnyway, .discardSavedState,
            .pause, .resume, .suspend, .open, .reveal,
            .takeSnapshot, .revertToSnapshot, .deleteSnapshot, .createStorageDisk,
            .trashStorageDisk, .createRemovableMedia, .editUSBAccessories, .clone, .delete,
            .showInFinder, .togglePopOut, .toggleFullscreen, .copyGuestClipboardToMac,
            .copyMacClipboardToGuest, .showGuestAgentStatus, .toggleSettingsPane:
            nil
        }
    }

    /// The request admission decides for this capability on `instance`, or
    /// `nil` when the VM's state names none — a capture or a clone from a
    /// state no mode is taken from.
    @MainActor
    func request(on instance: VMInstance) -> VMAdmission.Request? {
        switch self {
        case .info, .ipAddress, .snapshots, .reveal, .showInFinder:
            return .affordance(.inspect)
        case .start:
            return .start(recovery: false)
        case .startInRecovery:
            return .start(recovery: true)
        case .cancelGuestSetup:
            return .cancel(.guestSetup)
        case .stop, .restart:
            // Virtualization refuses the shutdown request to a paused guest:
            // restart resumes it first, and the stop verb refuses as a step,
            // which the app's Stop takes as a resume and then a stop.
            return instance.lifecycle.guestIsPaused ? .resume : .sessionAction(.requestStop)
        case .cancelRestart:
            return .cancelRestart
        case .reconnectNetwork:
            return .reconnectNetwork
        case .stopAnyway:
            // Only an agent runs it: a macOS guest's agent installed "For
            // everyone", connected.
            return instance.agentHubSnapshot.shutsDownIgnoringApps ? .sessionAction(.requestStop) : nil
        case .forceStop:
            return .sessionAction(.forceStop)
        case .discardSavedState:
            return .operation(.discardingSavedState)
        case .pause:
            return .operation(.pausing)
        case .resume:
            return .resume
        case .suspend:
            return .operation(.saving)
        case .open, .toggleSettingsPane:
            return .affordance(.display)
        case .takeSnapshot:
            guard
                let mode = VMAdmission.settledCaptureMode(
                    lifecycle: instance.lifecycle, facts: instance.admissionFacts)
            else { return nil }
            return .operation(.capturingSnapshot(mode))
        case .revertToSnapshot:
            // Which snapshot does not change the decision.
            return .operation(.bringUp(.reverting(snapshotID: UUID(), resumesAfter: false)))
        case .deleteSnapshot:
            return .operation(.deletingSnapshot)
        case .renameSnapshot, .setSnapshotNotes, .editStorageDisks, .editSharedDirectories,
            .editLiveSharedDirectories, .editConfiguration, .editRemovableMedia,
            .removeRemovableMedia, .forgetUSBPairing, .editLiveConfiguration, .switchNetworkMode,
            .switchNetworkMembership, .editPresentation, .rename, .editTags:
            return editClasses.map { .edit($0) }
        case .createStorageDisk:
            return .operation(.creatingStorageDisk)
        case .trashStorageDisk:
            return .operation(.removingStorageDisk)
        case .createRemovableMedia:
            return .operation(.creatingRemovableMedia)
        case .editUSBAccessories:
            // Which accessory does not change the decision.
            return .operation(.attachingUSB(registryID: 0))
        case .clone:
            guard
                let mode = VMAdmission.settledCloneMode(
                    lifecycle: instance.lifecycle, facts: instance.admissionFacts)
            else { return nil }
            return .operation(.copyingOut(mode))
        case .delete:
            return .operation(.deleting)
        case .togglePopOut:
            let opensWindow =
                VMDisplayPlacement.popOutAction(
                    hasWindow: instance.displayMode.hasWindow, mode: instance.displayMode) == .popOut
            return .affordance(opensWindow ? .externalDisplay : .detachedDisplay)
        case .toggleFullscreen:
            let opensWindow =
                VMDisplayPlacement.fullscreenAction(hasWindow: instance.displayMode.hasWindow)
                == .openWindow
            return .affordance(opensWindow ? .externalDisplay : .detachedDisplay)
        case .copyGuestClipboardToMac, .copyMacClipboardToGuest:
            guard instance.clipboardCommandsGap == nil else { return nil }
            return .affordance(.clipboard)
        case .showGuestAgentStatus:
            return .affordance(.guestAgentStatus)
        case .toggleGuestAgentDisk:
            return .affordance(.guestAgentDisk)
        }
    }
}

/// One edit of a VM's shared-directory list, by what it does to the list —
/// and the compiled-in rule for which capability it has to pass.
package enum SharedDirectoryListEdit: Hashable, Sendable, CaseIterable {
    /// Shares a folder beside the ones the list holds.
    case add
    /// Drops one share.
    case remove
    /// Changes one share in place — its read-only access.
    case change

    /// The capability this edit of a list holding `count` shares has to pass
    /// on a `guestOS` guest, `live` when the VM has a live session.
    ///
    /// A live session whose shares ride one device
    /// (``VMGuestOS/sharesDirectoriesThroughOneDevice``) swaps that device's
    /// share for any edit that leaves it with at least one; every other edit,
    /// adding the first share or removing the last among them, changes what
    /// the machine is built from. `VMStateFieldClassesTests` pins this rule to
    /// ``VMConfiguration/fieldClasses``.
    func capability(onListOf count: Int, guestOS: VMGuestOS, live: Bool) -> VMCapability {
        guard live, guestOS.sharesDirectoriesThroughOneDevice else { return .editSharedDirectories }
        let keepsAShare =
            switch self {
            case .add, .change: count >= 1
            case .remove: count >= 2
            }
        return keepsAShare ? .editLiveSharedDirectories : .editSharedDirectories
    }
}

/// Where every per-VM capability predicate is derived, for the headless verbs
/// and every surface that offers them.
///
/// Three levels, because the surfaces genuinely read three:
/// ``isApplicable(_:to:)`` for what to *show*, ``isAvailable(_:on:)`` for what
/// to *enable*, ``accepts(_:on:)`` for what a verb takes when the user commits.
///
/// Headless: it imports no AppKit and holds no titles. What a command is called
/// on each surface belongs to ``VMCommand``, and a menu's structure to the menu.
@MainActor
package struct VMCapabilityCatalog {
    let library: VMLibrary

    /// How admission decides `capability` on `instance` right now, in
    /// `posture`; `nil` when the VM's state names no request for it.
    ///
    /// The one reading every level below is taken from, and the same decision
    /// ``VMActivity`` commits — so what a surface offers and what a verb takes
    /// agree by construction.
    ///
    /// Stop Anyway layers one rule over admission's: the agent that runs
    /// it runs nothing while the guest is paused.
    func decision(
        _ capability: VMCapability, on instance: VMInstance, posture: VMAdmission.Posture
    ) -> VMAdmission.Decision? {
        guard let request = capability.request(on: instance) else { return nil }
        let decision = instance.activity.decide(request, posture: posture)
        if capability == .stopAnyway, decision == .admit, instance.lifecycle.guestIsPaused {
            return .refuse(.guestPaused)
        }
        return decision
    }

    /// Whether the VM's own state admits `capability` at all — the level a
    /// surface that *hides* an unavailable command reads.
    ///
    /// An operation holding the VM is no reason to hide one: a VM that can be
    /// snapshotted still shows Take Snapshot while another operation runs,
    /// dimmed. Nor is the app's termination, another copy of Kernova
    /// holding the VM, a rule that takes the VM stopped, a stop request
    /// still being sent, or a paused guest.
    package func isApplicable(_ capability: VMCapability, to instance: VMInstance) -> Bool {
        switch decision(capability, on: instance, posture: .offer) {
        case .admit, .join, .wait, .refuse(.busy), .refuse(.terminating), .refuse(.heldByAnotherCopy),
            .refuse(.takesStoppedVM), .refuse(.stopRequestInFlight), .refuse(.guestPaused):
            true
        case .refuse, nil: false
        }
    }

    /// Whether `capability` can be invoked right now — the level every
    /// `isEnabled` and every menu- or toolbar-validation reads.
    package func isAvailable(_ capability: VMCapability, on instance: VMInstance) -> Bool {
        decision(capability, on: instance, posture: .offer) == .admit
    }

    /// Why the clipboard commands can't be invoked on `instance`, for a
    /// surface to say beside them: the VM's
    /// ``VMInstance/clipboardCommandsGap`` while its state takes the clipboard
    /// (a running, unpaused guest whose agent carries one), and `nil`
    /// otherwise — where they can be invoked, and where the VM's state
    /// already shows why not.
    package func clipboardCommandsGap(on instance: VMInstance) -> ClipboardCommandsGap? {
        guard instance.activity.decide(.affordance(.clipboard), posture: .offer) == .admit else { return nil }
        return instance.clipboardCommandsGap
    }

    /// Whether writing `value` to `key` on `instance` can be invoked right now:
    /// the capability the configuration verb gates it on, and the key's own
    /// refusals — what a control writing one key reads for its `isEnabled`.
    package func isAvailable(
        _ key: VMConfigurationKey, writing value: String, on instance: VMInstance
    ) -> Bool {
        isAvailable(key.capability(writing: value), on: instance)
            && key.accepts(value, for: instance, in: library)
    }

    /// How turning Ephemeral Mode on is taken.
    package enum EphemeralModeEnable: Equatable {
        /// The `ephemeral` key takes the write: a snapshot stands as the baseline.
        case writing
        /// The VM has no snapshot, so the enable captures one to stand as the
        /// baseline.
        case capturingBaseline
    }

    /// How turning Ephemeral Mode on for `instance` is taken, `nil` when the
    /// mode is on or the VM can neither name a baseline nor capture one — the
    /// level the no-snapshot caption reads, which an operation holding the VM
    /// does not move.
    package func ephemeralModeEnable(on instance: VMInstance) -> EphemeralModeEnable? {
        guard !instance.hostState.ephemeralModeEnabled else { return nil }
        // The baseline an enable defaults to, the same answer the key reads.
        if instance.snapshotManifest.defaultEphemeralBaseline(preferring: nil) != nil {
            return .writing
        }
        return isApplicable(.takeSnapshot, to: instance) ? .capturingBaseline : nil
    }

    /// Whether turning Ephemeral Mode on for `instance` can be invoked right
    /// now — what every Ephemeral Mode switch reads for its `isEnabled` while
    /// off.
    package func isEphemeralModeEnableAvailable(on instance: VMInstance) -> Bool {
        let key = VMConfigurationKeyRegistry.ephemeral
        switch ephemeralModeEnable(on: instance) {
        case .writing:
            return isAvailable(key, writing: String(true), on: instance)
        case .capturingBaseline:
            return isAvailable(key.capability(writing: String(true)), on: instance)
                && isAvailable(.takeSnapshot, on: instance)
        case nil:
            return false
        }
    }

    /// What one edit of a VM's shared-directory list is offered as.
    package enum SharedDirectoriesOffer: Equatable {
        /// The edit is taken now, as a write this capability admits.
        case offered(VMCapability)
        /// The VM takes a live share swap, and this edit is none: it adds the
        /// first share or removes the last, which only a stopped VM takes.
        case changesSharingDevice
        /// The VM's state refuses the write this capability admits.
        case unavailable(VMCapability)

        /// Whether the edit is taken now.
        package var isOffered: Bool {
            if case .offered = self { return true }
            return false
        }
    }

    /// What `edit` of `instance`'s shared-directory list is offered as right
    /// now, in `posture`: the capability ``SharedDirectoryListEdit`` names
    /// for it, as admission decides that capability — what the share verbs
    /// commit by and every control offering one of their edits renders from.
    package func sharedDirectoriesOffer(
        _ edit: SharedDirectoryListEdit, on instance: VMInstance,
        posture: VMAdmission.Posture = .offer
    ) -> SharedDirectoriesOffer {
        let capability = edit.capability(
            onListOf: instance.configuration.sharedDirectories?.count ?? 0,
            guestOS: instance.configuration.guestOS, live: instance.liveSessionID != nil)
        let takes: (VMCapability) -> Bool =
            switch posture {
            case .offer: { isAvailable($0, on: instance) }
            case .commit: { accepts($0, on: instance) }
            }
        if takes(capability) { return .offered(capability) }
        return capability == .editSharedDirectories && takes(.editLiveSharedDirectories)
            ? .changesSharingDevice : .unavailable(capability)
    }

    /// Where bringing one VM in front of the user lands.
    package enum RevealSurface: Equatable {
        /// The VM's own display window — the pop-out or fullscreen host.
        case displayWindow
        /// The library window, selected on the VM — which is also where an
        /// inline display lives.
        case library
    }

    /// Which window a request to bring `instance` in front of the user puts on
    /// screen — the derivation ``VMCommandCore/reveal(_:)``'s surfacing and the
    /// status item's per-VM command both read.
    ///
    /// Two terms. The ``VMCapability/open`` gate decides whether a display is
    /// the right thing to surface at all, so a VM with none lands on its library
    /// row. The display preference decides where that display lives: an inline
    /// one *is* part of the library window, so the library is what comes
    /// forward for it.
    package func revealSurface(for instance: VMInstance) -> RevealSurface {
        guard accepts(.open, on: instance),
            instance.hostState.displayPreference != .inline
        else { return .library }
        return .displayWindow
    }

    /// What this VM's stop slot performs — the derivation every surface sharing
    /// that slot renders and dispatches from.
    ///
    /// An Ephemeral VM's discard is routed to a baseline revert, so the slot
    /// names that outcome; the plain discard is what a VM without a baseline
    /// gets.
    package func stopAction(for instance: VMInstance) -> VMInstance.StopAction {
        guard isApplicable(.discardSavedState, to: instance) else { return .stop }
        return instance.ephemeralBaselineSnapshot == nil ? .discardSavedState : .revertToBaseline
    }

    /// How Cancel Restart is offered for `instance` — what every menu listing
    /// it renders — or `nil` while no restart is owed to its live session.
    package func cancelRestartOffer(for instance: VMInstance) -> VMInstance.CancelRestartOffer? {
        guard isApplicable(.cancelRestart, to: instance) else { return nil }
        return VMInstance.CancelRestartOffer(
            decision: decision(.cancelRestart, on: instance, posture: .offer),
            asks: instance.ephemeralBaselineSnapshot != nil, on: instance.lifecycle)
    }

    /// What a group's action does to one VM, by the capabilities its state
    /// offers now — the derivation a group's menu counts and every door's
    /// group action acts by.
    enum GroupActionStanding: Equatable {
        /// The action takes the VM, by this step.
        case acts(GroupActionStep)
        /// The VM's state is not one the action acts on.
        case passedOverByState
        /// Admission refuses the step for something other than the VM's state.
        case refused(VMAdmission.Refusal)
        /// The start would begin the guest setup the VM still owes, which never
        /// begins unattended (``VMHostState/startsAutomaticallyOnLaunch``).
        case owesGuestSetup
    }

    /// The single-VM verb a group action takes one VM by.
    enum GroupActionStep: Equatable, CaseIterable {
        case start
        case resume
        case suspend
        case stop
        case restart

        /// The capability whose availability offers this step.
        var capability: VMCapability {
            switch self {
            case .start: .start
            case .resume: .resume
            case .suspend: .suspend
            case .stop: .stop
            case .restart: .restart
            }
        }

        /// The verb the step performs.
        var verb: VMVerb {
            switch self {
            case .start: .start
            case .resume: .resume
            case .suspend: .suspend
            case .stop: .stop
            case .restart: .restart
            }
        }

        /// The steps `action` takes a VM by, in the order they are tried.
        ///
        /// Resume before Start: a suspended VM takes both and they restore it
        /// alike, and Resume is what its own control is called.
        static func steps(of action: VMGroupAction) -> [GroupActionStep] {
            switch action {
            case .start: [.resume, .start]
            case .suspend: [.suspend]
            case .stop: [.stop]
            case .restart: [.restart]
            }
        }
    }

    /// What `action` does to `instance` now.
    ///
    /// Read at the offer posture, as a menu item's enablement is: a VM held by
    /// work in flight is refused rather than joined or waited for. Two rules
    /// narrow the capabilities. A start that would begin a guest setup is
    /// passed over — the unattended start the action commits refuses one
    /// anyway (``VMCommandCore/StartPolicy/group``). And Stop and Restart
    /// take running guests only: a paused guest's stop takes a resume first,
    /// and a suspended VM's discards its saved state (``discardSavedState``).
    func groupAction(_ action: VMGroupAction, on instance: VMInstance) -> GroupActionStanding {
        var refusal: VMAdmission.Refusal?
        for step in GroupActionStep.steps(of: action) {
            switch decision(step.capability, on: instance, posture: .offer) {
            case .admit:
                if step == .start,
                    case .setup = VMAdmission.startWork(recovery: false, facts: instance.admissionFacts)
                {
                    return .owesGuestSetup
                }
                if step == .stop || step == .restart, instance.lifecycle.guestIsPaused { return .passedOverByState }
                return .acts(step)
            case .refuse(.invalidState), .refuse(.heldByAnotherCopy), .join, .wait, nil:
                continue
            case .refuse(let reason):
                refusal = refusal ?? reason
            }
        }
        return refusal.map { .refused($0) } ?? .passedOverByState
    }

    /// Where a VM stands on the macOS account it was set up with.
    enum GuestAccountState: Equatable {
        /// Nothing to create: the VM names no account, or this host's
        /// Virtualization can deliver none.
        case none
        /// The account is named and nobody has supplied its password.
        case owed(GuestAccountIntent)
        /// The account is named and answered for.
        case answered(GuestAccountIntent, GuestAccountPassword)
    }

    /// What `instance` still owes its guest about that account, and what has been
    /// supplied for it.
    ///
    /// The one spelling of the three facts every reader needs some part of: the
    /// VM names an account, this host's Virtualization can deliver one, and
    /// somebody has supplied the password. macOS reads the account on the first
    /// boot after restore and on no other, so a boot carrying none does not
    /// postpone it — it destroys it, which is why a start refuses
    /// ``GuestAccountState/owed(_:)`` rather than proceeding
    /// (``CommandError/guestAccountPasswordRequired(_:)``).
    func guestAccountState(of instance: VMInstance) -> GuestAccountState {
        guard let account = Self.deliverableGuestAccount(of: instance.configuration) else {
            return .none
        }
        guard let password = library.heldGuestAccountPassword(for: instance) else {
            return .owed(account)
        }
        return .answered(account, password)
    }

    /// The account a VM configured as `configuration` names for its guest, or
    /// `nil` when it names none or this host's Virtualization can deliver none.
    static func deliverableGuestAccount(of configuration: VMConfiguration) -> GuestAccountIntent? {
        guard MacOSGuestProvisioning.hostSupportsProvisioning else { return nil }
        return configuration.pendingGuestAccount
    }

    /// Whether the stop slot can be invoked now.
    ///
    /// The slot stands for two capabilities, and layers the baseline's own rule
    /// over them: a VM already resting on its baseline's saved state has nothing
    /// to revert, and a revert that would restore what is already there is an
    /// action with no outcome to offer.
    package func isStopActionAvailable(on instance: VMInstance) -> Bool {
        guard !instance.isRestingAtEphemeralBaseline else { return false }
        return isAvailable(.stop, on: instance) || isAvailable(.discardSavedState, on: instance)
    }

    /// Whether a commit of `capability` would be taken once `discard` lands —
    /// so work that follows a discard is known to be admitted before the
    /// irreversible step is taken, with every other blocker answering exactly
    /// as it will answer the verb.
    func accepts(
        _ capability: VMCapability, on instance: VMInstance, after discard: VMSavedStateDiscard
    ) -> Bool {
        guard let request = capability.request(on: instance) else { return false }
        switch instance.activity.decide(request, posture: .commit, after: discard) {
        case .admit, .join, .wait: return true
        case .refuse: return false
        }
    }

    /// Whether a commit of `capability` is taken now — what a verb's own guard
    /// asks, and what a refusal names as accepted.
    ///
    /// Wider than ``isAvailable(_:on:)`` only where the commit posture is: a
    /// Start of a VM holding a saved state restores it, and a Start or Resume
    /// during the bring-up it asks for joins it.
    package func accepts(_ capability: VMCapability, on instance: VMInstance) -> Bool {
        switch decision(capability, on: instance, posture: .commit) {
        case .admit, .join, .wait: true
        case .refuse, nil: false
        }
    }
}
