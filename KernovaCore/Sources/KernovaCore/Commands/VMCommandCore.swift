import Foundation
import KernovaAgentHost
import KernovaCommandModel
import KernovaKit
import KernovaLogging
import KernovaTransferProgress

/// Whether somebody asked for one VM's bring-up in particular.
package enum VMBringUpPresence: Sendable, Equatable {
    /// Someone asked for this VM: its start runs the guest setup it still
    /// owes, and its display is readied as the app's posture allows.
    case attended
    /// Nobody asked for this VM in particular — a standing preference at
    /// launch, or an action on a whole group: its start begins no guest setup,
    /// and its display never takes key or the screen.
    case unattended
}

/// Every VM verb Kernova offers, typed end to end, beneath the AppKit UI and
/// every automation surface.
///
/// One method per verb, addressing VMs by ``VMSelector`` and refusing with
/// ``CommandError``. Every front door reaches VMs through this and nothing
/// else — the AppKit UI in process, a wire client through
/// ``VMCommandEnvelopeRouter`` — so each inherits identical addressing, state
/// gates, and consent semantics.
///
/// A verb refuses what it needs rather than asking for it, and the refusal says
/// what that is: a destructive verb called without consent refuses with
/// ``CommandError/confirmationRequired(_:)``, and a start of a VM still owing
/// its guest the macOS account it was set up with refuses with
/// ``CommandError/guestAccountPasswordRequired(_:)``. The first is answered by
/// re-issuing the call with the consent it takes as a parameter, the second by
/// the verb that supplies the answer and then a plain start. A verb whose
/// state needs a step of its own taken first refuses with
/// ``CommandError/stepRequired(_:)``, carrying that step as a request
/// ``take(_:)`` runs.
///
/// Holds no VM state of its own — ``VMLibrary`` owns which VMs exist and each
/// VM's ``VMActivity`` decides what it admits — so it is *not* `@Observable`:
/// there is nothing here for a view to watch.
///
/// It presents nothing and imports no AppKit. Anything a user has to see leaves
/// as a thrown ``CommandError`` at the call that caused it, or through
/// ``onFailure`` when no call is waiting; anything a user has to look at leaves
/// through ``surfaceDisplay``, ``readyDisplay`` or ``revealInLibrary``.
///
/// `@MainActor` because library state is UI-adjacent, all VZ work already runs
/// on per-VM `VMSession` actors, and command traffic is human-scale.
///
/// A verb that completes synchronously is spelled synchronously. A create,
/// clone or import registers its arrival with no suspension point between
/// deciding its destination and registering it, whether or not it then waits
/// — an import named by path awaits its sandbox grant before that decision:
/// a batch's destination reservations have to see each other's arrivals,
/// which one suspension point between them would break.
@MainActor
package final class VMCommandCore {
    /// What this core's verbs log to.
    let logger = KernovaLogger(subsystem: "app.kernova", category: "VMCommandCore")

    // MARK: - Collaborators

    let library: VMLibrary
    let lifecycle: VMLifecycleCoordinator
    let storageService: any VMStorageProviding
    let diskImageService: any DiskImageProviding
    let fileSystem: any FileSystemOperating
    let preferences: AppPreferences

    /// What a bounded wait for a guest to power off measures itself against —
    /// injected so a test crosses the deadline in one call rather than sleeping
    /// through it.
    let clock: any EngineClock

    /// Where every per-VM capability predicate is derived — this core's verb
    /// guards and every surface's enablement read the same one.
    var capabilities: VMCapabilityCatalog { library.capabilities }

    // MARK: - Adapter Hooks

    /// Puts a VM's display in front of the user — the detached window for a
    /// pop-out or fullscreen VM, keyboard focus in the inline display
    /// otherwise, with the library brought forward to carry it.
    ///
    /// A hook rather than a call: which surface a display lands on is an AppKit
    /// question, and the core answers none.
    var surfaceDisplay: ((VMInstance) -> Void)?

    /// Reports that a VM is coming up, and whether anyone asked for this VM's
    /// bring-up in particular, so its display can be readied to receive the
    /// guest.
    ///
    /// Asked on every bring-up. Whether anything is put on screen is the
    /// adapter's decision, taken from the app's own posture and that presence —
    /// a bring-up is not a request to look at the guest, which is what
    /// ``surfaceDisplay`` carries.
    var readyDisplay: ((VMInstance, VMBringUpPresence) -> Void)?

    /// Puts a library row with no display to surface in front of the user —
    /// a VM's or an arrival's, by identifier — with the library itself brought
    /// forward.
    ///
    /// A hook rather than a call, for the reason ``surfaceDisplay`` states —
    /// and a second hook rather than a flag on that one, because the two land
    /// on different surfaces and only the adapter knows either.
    var revealInLibrary: ((UUID) -> Void)?

    /// Selects a VM's bundle in the Finder, bringing the Finder forward.
    ///
    /// A hook rather than a call, for the reason ``surfaceDisplay`` states:
    /// what a file lands in front of the user through is an AppKit question.
    var revealInFinder: ((VMInstance) -> Void)?

    /// Receives every failure raised with no command call waiting on it — an
    /// Ephemeral baseline revert a power-off started, the boot chained off a
    /// finished install, a create, clone or import nobody waits on.
    ///
    /// Typed rather than flattened to a title and a message, so a failure that
    /// reaches a user this way offers the same recovery it would have offered a
    /// caller — the removable attachment a start failure names, above all.
    var onFailure: ((_ failure: CommandError, _ instance: VMInstance?) -> Void)?

    /// Gets this sandboxed process read access to a path an out-of-process
    /// client named.
    ///
    /// A hook rather than a call, for the reason ``surfaceDisplay`` states: the
    /// grant comes from an open panel, and the core presents none. Only the two
    /// verbs that take a path from a client with no file access of its own —
    /// the import and the shared-directory add — consult it.
    var sourceAuthority: (any SandboxSourceAuthorizing)?

    /// Takes the app down the way the status item's Quit does.
    ///
    /// A hook rather than a call, for the reason ``surfaceDisplay`` states: the
    /// quit is an AppKit termination, and the core performs none.
    var requestQuit: (() -> Void)?

    /// What the user's own attaches and detaches mean for what a guest takes
    /// back on its own: told of each, so the menu, the CLI and the pairing
    /// prompt's answer write the same rule. `nil` in a process that cannot pass
    /// accessories through.
    ///
    /// The lifecycle's own eject sweeps reach it not at all: a stop, a suspend
    /// or a snapshot capture takes an accessory off without the user asking,
    /// and must leave the pairing alone. Weak; its owner keeps it alive.
    weak var usbAccessoryPairings: USBAccessoryCoordinator?

    /// Measures the window or screen a starting VM's display is about to occupy,
    /// for `displaySizesToWindow` — `nil` when nothing can measure one.
    ///
    /// A hook rather than a call, for the reason ``surfaceDisplay`` states: what
    /// a display will land on is an AppKit question.
    var displayBootSurface: ((VMInstance) -> DisplayBootSurface?)?

    #if DEBUG
    /// Runs right after an attachment removal resolves sharing off-main — in
    /// place of whatever a user does through the still-live menu key
    /// equivalents while that resolve is in flight.
    var afterSharingResolveForTesting: (@MainActor () async -> Void)?
    #endif

    /// Receives what the launch's starts of the VMs marked to start
    /// automatically left undone, once every start then under way has ended
    /// (``startAtLaunch(_:)``).
    var onLaunchStartsUndone: (([VMGroupActionResult]) -> Void)?

    /// Where the launch's starts stand (``startAtLaunch(_:)``).
    let launchStarts = VMLaunchStarts()

    // MARK: - Observation

    let broadcaster = VMLibraryEventBroadcaster()

    /// The re-arming observation feeding ``broadcaster``, live only while
    /// somebody is reading a stream.
    private var eventLoop: ObservationLoop?

    /// Each row's name at the last emission, diffed against the library to
    /// decide what changed.
    private var lastObserved: [UUID: String] = [:]

    // MARK: - Initialization

    /// A core over `library`.
    init(
        library: VMLibrary,
        lifecycle: VMLifecycleCoordinator,
        storageService: any VMStorageProviding,
        diskImageService: any DiskImageProviding,
        fileSystem: any FileSystemOperating,
        preferences: AppPreferences,
        clock: any EngineClock = makePlatformEngineClock()
    ) {
        self.library = library
        self.lifecycle = lifecycle
        self.storageService = storageService
        self.diskImageService = diskImageService
        self.fileSystem = fileSystem
        self.preferences = preferences
        self.clock = clock

        // An Ephemeral Mode VM goes back to its baseline at the end of every
        // session, however it ended — so the handler belongs with the revert
        // verb rather than with whichever surface asked for the stop.
        library.onUnsettledSession = { [weak self] instance in
            self?.ephemeralBaselineRevert(for: instance).map { [$0] } ?? []
        }
        // The installer disk waits for the agents it carries, whichever
        // surface asked for the mount — so the handler belongs with the
        // guest-agent-disk verb rather than with any of them.
        library.onCurrentAgentsArrived = { [weak self] instance, scopes in
            self?.recordCurrentAgents(scopes, on: instance)
        }
        // A power-off takes the installer disk, its copy and the virtio copy
        // with it; a suspend keeps them for the resume.
        library.onGuestPoweredOff = { [weak self] instance in
            self?.detachGuestAgentDisk(from: instance)
            GuestAgentDiskCopies.removeAll(in: instance.bundleLayout)
        }
        library.onArrivalFailed = { [weak self] arrival, error in
            self?.arrivalFailed(arrival, with: error)
        }
        library.onMarkedToStartAtLaunch = { [weak self] instance in
            self?.startAtLaunch(instance)
        }
        broadcaster.onSubscriberCountChanged = { [weak self] count in
            self?.reconcileEventLoop(subscriberCount: count)
        }
    }

    // MARK: - Resolution

    /// The library row `selector` names, a VM's or an arrival's.
    func resolveEntry(_ selector: VMSelector) throws -> AddressableEntry {
        let entries = library.entries.compactMap(\.addressable)
        let found: AddressableEntry? =
            switch selector {
            case .id(let id): entries.first { $0.id == id }
            case .name(let text): NameRule.sibling(named: text, in: entries, name: \.name)
            case .idOrName(let text):
                NameRule.sibling(identifiedOrNamedBy: text, in: entries, id: \.id, name: \.name)
            }
        guard let found else { throw CommandError.notFound(selector) }
        return found
    }

    // MARK: - Reads Under Way

    /// Whether a bundle read under way can change what a request about
    /// `subject` answers — the one rule every front door waits by
    /// (``awaitReads(changing:)``).
    ///
    /// Only the read of a bundle no VM is built from can
    /// (``VMLibrary/membershipReads``): its landing can add a VM, under an
    /// identifier and a name nobody knows until it lands. So a request about
    /// every VM waits on each such read; one about a folder's members, only
    /// while one of them is no row of the library; one naming a VM by
    /// identifier, only while no row has it, since a VM keeps its identifier
    /// for as long as the library holds it. One naming a VM by name waits on
    /// the reads that could give that name to another bundle
    /// (``VMLibrary/assignedNames(_:)``): every one while the name is not the
    /// one its VM's bundle stores, else those of bundles that could precede
    /// it in ``VMNameOrder`` — which a bundle added to the VMs folder after
    /// the VM's never can.
    package func readsCanChange(_ subject: VMRequestSubject) -> Bool {
        let pending = library.membershipReads
        guard !pending.isEmpty else { return false }
        switch subject {
        case .everyVM:
            return true
        case .members(let ids):
            let rows = Set(library.entries.compactMap(\.addressable).map(\.id))
            return !ids.isSubset(of: rows)
        case .vm(let selector):
            guard let found = try? resolveEntry(selector) else { return true }
            switch selector {
            case .id: return false
            case .idOrName(let text) where UUID(uuidString: text) == found.id: return false
            case .name, .idOrName: return Self.reads(pending, canTakeTheNameOf: found)
            }
        }
    }

    /// Whether the landing of any of `pending` could take from `entry` the
    /// name it goes by.
    private static func reads(_ pending: [VMLibrary.BundleRead], canTakeTheNameOf entry: AddressableEntry) -> Bool {
        guard case .vm(let instance) = entry, instance.name == instance.bundle.configuration.name else {
            return true
        }
        let order = entry.nameClaim.order
        return pending.contains { VMNameOrder.earliest(publishedAt: $0.listed.dateAdded) < order }
    }

    /// Returns once no bundle read under way can change what a request about
    /// `subject` answers (``readsCanChange(_:)``) — at once when none can —
    /// or once the calling task is cancelled: the request's own wait, which
    /// holds nothing else back.
    package func awaitReads(changing subject: VMRequestSubject) async {
        while readsCanChange(subject), !Task.isCancelled {
            await library.nextReadEnds()
        }
    }

    /// The one VM `selector` names; an arrival it names is refused as busy
    /// with its create, clone or import.
    func resolve(_ selector: VMSelector) throws -> VMInstance {
        switch try resolveEntry(selector) {
        case .vm(let instance): instance
        case .arriving(let arrival): throw busy(arrival)
        }
    }

    /// The refusal every VM verb addressed to an arrival raises.
    func busy(_ arrival: VMArrival) -> CommandError {
        .busy(vm: summary(arrival), operation: arrival.kind.displayNoun.lowercased())
    }

    func summary(_ instance: VMInstance) -> VMSummary {
        instance.summary(
            ipAddress: library.guestAddresses.address(for: instance))
    }

    /// An arrival as a listing names it: ``VMReportedStatus/preparing``, and
    /// the address its configuration answers with nothing live.
    func summary(_ arrival: VMArrival) -> VMSummary {
        VMSummary(
            id: arrival.id, name: arrival.name, status: .preparing,
            ipAddress: GuestAddressObserver.unwatchedAddress(of: arrival.configuration),
            heldByAnotherCopy: false)
    }

    func summary(_ entry: AddressableEntry) -> VMSummary {
        switch entry {
        case .vm(let instance): summary(instance)
        case .arriving(let arrival): summary(arrival)
        }
    }

    // MARK: - State Gates

    /// The verbs `instance` accepts in the state it is in right now — what an
    /// ``CommandError/invalidState(vm:current:allowed:)`` refusal names.
    ///
    /// A projection of ``VMCapabilityCatalog``, in ``VMCapability``'s
    /// declaration order. Three capabilities carry ``VMVerb/stop``, so the
    /// first one a state admits places it and the rest fall away.
    func allowedVerbs(for instance: VMInstance) -> [VMVerb] {
        var verbs: [VMVerb] = []
        for capability in VMCapability.allCases {
            guard let verb = capability.verb, !verbs.contains(verb),
                capabilities.accepts(capability, on: instance)
            else { continue }
            verbs.append(verb)
        }
        return verbs
    }

    /// Refuses `capability` when `instance` will not take it.
    func require(_ capability: VMCapability, on instance: VMInstance) throws {
        try require(anyOf: [capability], on: instance)
    }

    /// Refuses unless `instance` takes at least one of `options` — for the
    /// commands one control reaches through more than one capability, the
    /// suspended VM's Stop that discards its saved state above all.
    func require(anyOf options: [VMCapability], on instance: VMInstance) throws {
        guard !options.contains(where: { capabilities.accepts($0, on: instance) }) else { return }
        throw refusal(for: options, on: instance)
    }

    /// What a refused ``require(anyOf:on:)`` throws: the refusal admission
    /// gave the first option, preferring one the user can wait out.
    ///
    /// Internal because a caller that decided a capability's fate somewhere
    /// other than ``require(anyOf:on:)`` still owes the user the refusal that
    /// verb would have raised.
    func refusal(for options: [VMCapability], on instance: VMInstance) -> CommandError {
        let refusals = options.compactMap { option -> (verb: VMVerb?, reason: VMAdmission.Refusal)? in
            guard case .refuse(let reason) = capabilities.decision(option, on: instance, posture: .commit)
            else { return nil }
            return (option.verb, reason)
        }
        let busy = refusals.first {
            if case .busy = $0.reason { return true }
            return false
        }
        let refused = busy ?? refusals.first
        return admissionRefusal(
            refused?.reason ?? .invalidState, on: instance,
            verb: refused?.verb ?? options.lazy.compactMap(\.verb).first)
    }

    /// The one mapping from an admission refusal to the command vocabulary,
    /// and the one record of a refused verb: every refusal a verb reports
    /// passes here once, so each is logged once. `verb` is `nil` only for an
    /// affordance no wire verb performs.
    func admissionRefusal(
        _ reason: VMAdmission.Refusal, on instance: VMInstance, verb: VMVerb?
    ) -> CommandError {
        let error = commandError(for: reason, on: instance, verb: verb)
        logger.log(
            .notice,
            "Refused \(verb?.rawValue ?? "an affordance", privacy: .public) for '\(instance.name, privacy: .public)': \(error.message(in: .log), privacy: .public)"
        )
        return error
    }

    /// What `reason` reads as in the command vocabulary, unrecorded — what a
    /// verb reports goes through ``admissionRefusal(_:on:verb:)``. `verb` is
    /// the bring-up an identity conflict's refusal is worded and routed for.
    func commandError(
        for reason: VMAdmission.Refusal, on instance: VMInstance, verb: VMVerb? = nil
    ) -> CommandError {
        switch reason {
        case .busy(let kind):
            .busy(
                vm: summary(instance), operation: Self.busyDescription(kind),
                processEnd: instance.processEndInstruction)
        case .invalidState:
            invalidState(instance)
        case .takesStoppedVM(let change):
            .changeTakesStoppedVM(vm: summary(instance), current: instance.status, change: change)
        case .removed:
            .notFound(.id(instance.id))
        case .identityConflict(let conflict) where conflict.reason == .macAddress:
            .stepRequired(duplicateMACAddressRequirement(conflict, on: instance, verb: verb))
        case .identityConflict(let conflict) where conflict.asks:
            .confirmationRequired(
                DuplicateMachineIDQuestion.prompt(
                    verb: verb,
                    names: (instance.name, conflict.other.name, conflict.other.heldByAnotherCopy)))
        case .identityConflict(let conflict):
            .conflict(
                vm: summary(instance), with: summary(conflict.other),
                reason: conflict.reason)
        case .accessoryHeld(let holder):
            .operationFailed(
                verb: .editUSBAccessory,
                message: "That USB accessory is in use by \u{201C}\(holder.name)\u{201D}.")
        case .usbPassthroughUnavailable(let gap):
            gap.refusal
        case .terminating:
            .terminating
        case .heldByAnotherCopy:
            .heldByAnotherCopy(vm: summary(instance))
        case .stopRequestInFlight:
            .busy(vm: summary(instance), operation: "asking its guest to shut down")
        case .guestPaused:
            .stepRequired(pausedStopRefusal(instance))
        case .ephemeralBaselineUnreadable:
            .operationFailed(
                verb: verb ?? .start, title: Self.bringUpFailureTitle(verb, on: instance),
                message: Self.ephemeralBaselineUnreadableMessage)
        case .symbolicLinkInBundle(let link):
            .operationFailed(
                verb: verb ?? .start, title: Self.bringUpFailureTitle(verb, on: instance),
                message: link.statement(below: instance.bundleURL))
        case .bundleNotAtItsPath:
            .operationFailed(
                verb: verb ?? .setConfiguration,
                message: VMBundleNotAtItsPath(url: instance.bundleURL).errorDescription ?? "")
        }
    }

    /// The heading a bring-up `verb` of `instance` that admission refused is
    /// reported under.
    private static func bringUpFailureTitle(_ verb: VMVerb?, on instance: VMInstance) -> String {
        "Couldn\u{2019}t \(bringUpTitle(verb)) \u{201C}\(instance.name)\u{201D}"
    }

    /// Why a bring-up of an Ephemeral Mode VM whose baseline's settings can't
    /// be read is refused.
    static let ephemeralBaselineUnreadableMessage =
        "Kernova can\u{2019}t read the snapshot Ephemeral Mode returns this virtual machine to, "
        + "so it can\u{2019}t undo this session\u{2019}s changes. "
        + "Choose File > Check Config Files\u{2026} to review it."

    /// The control a bring-up `verb` performs is named by: the Resume a
    /// restore performs, the Restart, or the Start.
    nonisolated static func bringUpTitle(_ verb: VMVerb?) -> String {
        switch verb {
        case .resume, .revertToSnapshot: "Resume"
        case .restart: "Restart"
        default: "Start"
        }
    }

    /// What a VM held by an operation of `kind` is busy doing, as a refusal
    /// reads it out ("is busy \(…)").
    static func busyDescription(_ kind: VMOperationKind) -> String {
        switch kind {
        case .bringUp(.guestStart(.starting)): "starting"
        case .bringUp(.guestStart(.restoringSavedState)): "restoring its saved state"
        case .bringUp(.settingUp(.macOSInstall)): "installing macOS"
        case .bringUp(.settingUp(.linuxImageDownload)): "downloading its installer image"
        case .bringUp(.reverting): "reverting to a snapshot"
        case .pausing: "pausing"
        case .resuming: "resuming"
        case .saving: "suspending"
        case .capturingSnapshot: "taking a snapshot"
        case .deletingSnapshot: "deleting a snapshot"
        case .attachingUSB: "attaching a USB accessory"
        case .detachingUSB: "detaching a USB accessory"
        case .reconcilingMedia: "updating its removable media"
        case .forceStopping: "force stopping"
        case .discardingSavedState: "discarding its saved state"
        case .deleting: "being deleted"
        case .creatingStorageDisk: "creating a storage disk"
        case .removingStorageDisk: "removing a storage disk"
        case .creatingRemovableMedia: "creating a removable disk"
        case .copyingOut: "being cloned"
        }
    }

    /// The refusal for a verb the VM's current state does not admit.
    func invalidState(_ instance: VMInstance) -> CommandError {
        .invalidState(
            vm: summary(instance), current: instance.status,
            allowed: allowedVerbs(for: instance), processEnd: instance.processEndInstruction)
    }

    /// The refusal for something the verb named on a VM that has no such thing
    /// — a snapshot identifier, an attachment identifier.
    ///
    /// A refusal, not a failure: the verb never ran, so it answers the way an
    /// unknown VM name does rather than the way a verb that ran and did not
    /// finish does.
    func itemNotFound(_ instance: VMInstance, item: String) -> CommandError {
        .itemNotFound(vm: summary(instance), item: item)
    }

    /// The authority for a path a client named, or the refusal a process that
    /// never wired one owes.
    func requireSourceAuthority(_ verb: VMVerb) throws -> any SandboxSourceAuthorizing {
        guard let sourceAuthority else {
            logger.log(
                .fault,
                "No sandbox source authority is wired; \(String(describing: verb), privacy: .public) cannot reach a named path"
            )
            assertionFailure("No sandbox source authority is wired for \(verb)")
            throw CommandError.operationFailed(
                verb: verb,
                message: "Kernova cannot ask for permission to read that file right now.")
        }
        return sourceAuthority
    }

    /// Throws unless `write` landed whole.
    ///
    /// The one write convention every verb in the core shares: a change that
    /// was refused changes nothing, and one whose save failed says whether
    /// part of it landed.
    func requireSaved(_ write: VMLibrary.SettingsWrite, of instance: VMInstance, verb: VMVerb)
        throws
    {
        switch write {
        case .saved:
            return
        case .refused(let refusal):
            throw refusalError(refusal, on: instance, verb: verb)
        case .notSaved(let failure):
            throw CommandError.operationFailed(
                verb: verb,
                message: failure.landed.isEmpty
                    ? "The change to \u{201C}\(instance.name)\u{201D} was not saved."
                    : "The change to \u{201C}\(instance.name)\u{201D} was saved only in part: its configuration changed, but Kernova\u{2019}s own settings for it did not."
            )
        }
    }

    /// Admits a write of `classes` on `instance` and runs `write` with its
    /// permit, answering a refusal in the command vocabulary under `verb`.
    @discardableResult
    func edit<T>(
        _ classes: VMEditClasses, on instance: VMInstance, verb: VMVerb,
        _ write: (borrowing VMEditPermit) throws -> T
    ) throws -> T {
        do {
            return try instance.activity.edit(classes, write)
        } catch {
            throw failure(error, verb: verb, on: instance)
        }
    }

    /// The edit of what `capability` touches
    /// (``VMCapability/editClasses``).
    @discardableResult
    func edit<T>(
        _ capability: VMCapability, on instance: VMInstance, verb: VMVerb,
        _ write: (borrowing VMEditPermit) throws -> T
    ) throws -> T {
        guard let classes = capability.editClasses else {
            logger.log(
                .fault,
                "\(String(describing: capability), privacy: .public) names no edit class")
            assertionFailure("\(capability) names no edit class")
            throw invalidState(instance)
        }
        return try edit(classes, on: instance, verb: verb, write)
    }

    /// Applies `mutate` to what the VM's `config.json` holds as the edit
    /// `capability` makes, throwing unless it was admitted and landed
    /// (``requireSaved(_:of:verb:)``).
    func writeConfiguration(
        of instance: VMInstance, as capability: VMCapability, verb: VMVerb,
        _ mutate: (inout VMConfiguration) -> Void
    ) throws {
        try edit(capability, on: instance, verb: verb) { permit in
            try requireSaved(
                library.updateConfiguration(permit, mutate: mutate), of: instance, verb: verb)
        }
    }

    /// ``writeConfiguration(of:as:verb:_:)`` as a write of the operation
    /// `context` holds the VM for, returning once a removable-media change it
    /// makes is live in that operation's session
    /// (``VMLibrary/updateConfiguration(in:mutate:)``).
    func writeConfiguration(
        in context: borrowing VMOperationContext, verb: VMVerb,
        _ mutate: (inout VMConfiguration) -> Void
    ) async throws {
        let write = await library.updateConfiguration(in: context, mutate: mutate)
        try requireSaved(write, of: context.instance, verb: verb)
    }

    /// Runs `body` as the operation `kind` on `instance`, which rests where it
    /// started once `body` ends, answering what `body` returned, and answers
    /// any refusal or failure in the command vocabulary under `verb`
    /// (``failure(_:verb:on:)``).
    func perform<T>(
        _ kind: VMNonBringUpKind, on instance: VMInstance, verb: VMVerb,
        _ body: (borrowing VMOperationContext) async throws -> T
    ) async throws -> T {
        do {
            return try await instance.activity.perform(kind) { context in
                .rest(.asStarted, try await body(context))
            }
        } catch {
            throw failure(error, verb: verb, on: instance)
        }
    }

    /// The refusal a verb raises when the library turned its settings write
    /// away.
    func refusalError(
        _ refusal: VMLibrary.SettingsRefusal, on instance: VMInstance, verb: VMVerb
    ) -> CommandError {
        switch refusal {
        case .macAddressInUse(let conflict):
            macAddressRefusal(conflict, on: instance)
        case .diskImageInUse(let conflict):
            .conflict(vm: summary(instance), with: summary(conflict.other), reason: conflict.reason)
        case .noLibrary:
            .notFound(.id(instance.id))
        case .outsidePermit:
            invalidState(instance)
        case .heldByAnotherCopy:
            admissionRefusal(.heldByAnotherCopy, on: instance, verb: verb)
        }
    }

    /// Maps an error a lifecycle call threw into the command vocabulary.
    ///
    /// An admission refusal is mapped by ``admissionRefusal(_:on:verb:)`` — on the
    /// VM that refused, which for a pairing move is the VM that held the
    /// pairing — and a ``CommandError`` a body raised passes through as it is.
    func failure(_ error: Error, verb: VMVerb, on instance: VMInstance) -> CommandError {
        if let commandError = error as? CommandError { return commandError }
        if let shutdown = error as? GuestShutdownNotCarriedOut { return .shutdownNotCarriedOut(shutdown) }
        if let refused = error as? VMAdmissionRefusal {
            return admissionRefusal(refused.refusal, on: instance, verb: verb)
        }
        if let moved = error as? VMLibrary.PairingMoveRefused {
            return admissionRefusal(moved.refusal.refusal, on: moved.holder, verb: verb)
        }
        return .failed(verb: verb, error: error)
    }

    /// The agents ``GuestAgentPresentation`` lists for `instance`, as
    /// automation reads them: none without a session that reaches the agents.
    static func agentLines(of instance: VMInstance) -> [VMAgentLine] {
        (instance.agentPresentation?.agents ?? []).map { line in
            VMAgentLine(role: line.role, user: line.user, version: line.version, status: line.status.kind)
        }
    }

    // MARK: - Steps

    /// Takes one step a ``StepRequirement`` routes through, as the standalone
    /// request it is, asking nothing.
    func take(_ step: CommandStep) async throws {
        switch step {
        case .resume(let vm):
            try await resume(.id(vm.id), consent: .none)
        case .discardSavedState(let vm):
            try await stop(
                .id(vm.id), disposition: .graceful, consent: Consent([.forceStop]), timeout: nil)
        case .setConfiguration(let vm, let assignments):
            _ = try setConfiguration(.id(vm.id), assignments: assignments, consent: .none)
        }
    }

    // MARK: - Reads

    // `list`, `info`, `get` and `wait` first catch each VM they read up with
    // another copy of Kernova, through a read of its bundle
    // (``VMLibrary/catchUp(_:)``): the command socket is how a script sees
    // that copy's work, and it runs without this copy ever becoming active.

    /// The read of the row `selector` names (``resolveEntry(_:)``), a VM's
    /// once caught up with another copy of Kernova.
    package func info(_ selector: VMSelector) async throws -> VMInfo {
        let entry = try resolveEntry(selector)
        if let instance = entry.vm { await library.catchUp(instance) }
        return info(try resolveEntry(.id(entry.id)))
    }

    /// ``info(_:)`` as this copy holds the row now, reading no file of the
    /// bundle — for a read that cannot wait. A VM at rest still asks its
    /// bundle whether another copy of Kernova holds it
    /// (``VMActivity/probeOtherCopyHold()``), which waits on nothing.
    package func heldInfo(_ selector: VMSelector) throws -> VMInfo {
        let entry = try resolveEntry(selector)
        entry.vm?.activity.probeOtherCopyHold()
        return info(entry)
    }

    /// The VM `selector` names once caught up with another copy of Kernova
    /// through a read of its bundle (``VMLibrary/catchUp(_:)``), refused as
    /// ``resolve(_:)`` refuses it before the read and once it has landed.
    func caughtUp(_ selector: VMSelector) async throws -> VMInstance {
        let instance = try resolve(selector)
        await library.catchUp(instance)
        return try resolve(.id(instance.id))
    }

    /// Catches each VM `ids` names up with another copy of Kernova through a
    /// read of its bundle (``VMLibrary/catchUp(_:)``), passing over an
    /// identifier no VM has.
    package func catchUp(_ ids: [UUID]) async {
        for id in ids {
            guard case .vm(let instance)? = try? resolveEntry(.id(id)) else { continue }
            await library.catchUp(instance)
        }
    }

    /// The row's read as it stands, unrefreshed.
    func info(_ entry: AddressableEntry) -> VMInfo {
        switch entry {
        case .vm(let instance): info(instance)
        case .arriving(let arrival): info(arrival)
        }
    }

    private func info(_ instance: VMInstance) -> VMInfo {
        let config = instance.configuration
        let context = library.sidebarContext
        let subject = context.subject(of: instance)
        return VMInfo(
            id: instance.instanceID,
            name: instance.name,
            status: .runtime(instance.status),
            guestOS: config.guestOS,
            cpuCount: config.cpuCount,
            memoryBytes: config.memorySizeInBytes,
            networkMode: config.networkEnabled ? config.networkMode : nil,
            networkMembership: config.effectiveNetworkMembership?.rawValue,
            networkName: library.networks.networkName(of: config),
            macAddress: config.macAddress,
            ipAddress: library.guestAddresses.address(for: instance),
            agentStatus: instance.agentPresentation?.status.kind,
            hasSavedState: instance.hasSaveFile,
            savedStateKernovaVersion: instance.savedStateVersion,
            isEphemeral: subject.isEphemeral,
            snapshotCount: instance.snapshotManifest.snapshots.count,
            hasSnapshots: subject.hasSnapshots,
            guestAgent: subject.guestAgent,
            stateBucket: subject.state,
            bundlePath: instance.bundleURL.path(percentEncoded: false),
            heldByAnotherCopy: instance.heldByAnotherCopy,
            agents: Self.agentLines(of: instance),
            tags: context.tagNames(of: instance.hostState),
            createdAt: config.createdAt,
            lastRunAt: instance.hostState.lastRunAt
        )
    }

    /// An arrival described from what its write was asked for: no session, no
    /// saved state, no run recorded, no snapshots counted while
    /// ``VMInfo/hasSnapshots`` reads whether its source has any, and the
    /// bundle path it publishes at.
    private func info(_ arrival: VMArrival) -> VMInfo {
        let config = arrival.configuration
        let context = library.sidebarContext
        let subject = context.subject(of: arrival)
        return VMInfo(
            id: arrival.id,
            name: arrival.name,
            status: .preparing,
            guestOS: config.guestOS,
            cpuCount: config.cpuCount,
            memoryBytes: config.memorySizeInBytes,
            networkMode: config.networkEnabled ? config.networkMode : nil,
            networkMembership: config.effectiveNetworkMembership?.rawValue,
            networkName: library.networks.networkName(of: config),
            macAddress: config.macAddress,
            ipAddress: GuestAddressObserver.unwatchedAddress(of: config),
            agentStatus: nil,
            hasSavedState: false,
            savedStateKernovaVersion: nil,
            isEphemeral: subject.isEphemeral,
            snapshotCount: 0,
            hasSnapshots: subject.hasSnapshots,
            guestAgent: subject.guestAgent,
            stateBucket: subject.state,
            bundlePath: arrival.destinationURL.path(percentEncoded: false),
            heldByAnotherCopy: false,
            agents: [],
            tags: context.tagNames(of: arrival.starting.hostState),
            createdAt: config.createdAt,
            lastRunAt: nil
        )
    }

    /// How the guest's address stands: the one Kernova has seen it use, or why
    /// there is none.
    func ipAddress(of selector: VMSelector) throws -> GuestAddressReading {
        library.guestAddresses.reading(for: try resolve(selector))
    }

    /// The VM's named restore points, newest first.
    package func snapshots(of selector: VMSelector) throws -> [SnapshotSummary] {
        let instance = try resolve(selector)
        return instance.snapshotManifest.ordered.map { snapshotSummary($0, on: instance) }
    }

    func snapshotSummary(_ snapshot: VMSnapshot, on instance: VMInstance) -> SnapshotSummary {
        SnapshotSummary(
            id: snapshot.id,
            name: snapshot.name,
            notes: snapshot.notes,
            kind: snapshot.kind,
            createdAt: snapshot.createdAt,
            isCurrent: instance.snapshotManifest.currentID == snapshot.id,
            isEphemeralBaseline: instance.isEphemeralBaseline(snapshot)
        )
    }

    // MARK: - Observation

    /// A stream of the library's row and name changes, for a reader that
    /// keeps its own record of the library.
    ///
    /// Each element is every change one pass over the library found, in the
    /// order found, so a launch or a batch import lands as one element. Each
    /// call returns its own stream; ending iteration drops it.
    func events() -> AsyncStream<[VMLibraryEvent]> {
        broadcaster.stream()
    }

    /// Runs the diffing observation only while somebody is reading a stream.
    private func reconcileEventLoop(subscriberCount: Int) {
        if subscriberCount > 0 {
            guard eventLoop == nil else { return }
            // Seeded before arming, so a fresh subscriber is told what changes
            // from here rather than replayed the library it can already list.
            lastObserved = currentNames()
            eventLoop = observeRecurring(
                track: { [weak self] in _ = self?.currentNames() },
                apply: { [weak self] in self?.emitLibraryChanges() })
        } else {
            eventLoop?.cancel()
            eventLoop = nil
            lastObserved = [:]
        }
    }

    /// Every row's name, by identifier: what a ``VMLibraryEvent`` reports.
    private func currentNames() -> [UUID: String] {
        var names: [UUID: String] = [:]
        for entry in library.entries.compactMap(\.addressable) {
            names[entry.id] = entry.name
        }
        return names
    }

    /// Emits one batch carrying every row and name that moved since the last
    /// pass.
    ///
    /// A diff rather than per-site emission: every verb and every reconcile
    /// with disk lands in the same model, so one reader of that model reports
    /// them all and no path can forget to. The VM an arrival becomes keeps
    /// its identifier, so its adoption is no new row.
    private func emitLibraryChanges() {
        let current = currentNames()
        var batch: [VMLibraryEvent] = []
        for entry in library.entries.compactMap(\.addressable) {
            switch lastObserved[entry.id] {
            case nil: batch.append(.added(summary(entry)))
            case let before? where before != entry.name:
                batch.append(.renamed(id: entry.id, from: before, to: entry.name))
            default: break
            }
        }
        for (id, before) in lastObserved where current[id] == nil {
            batch.append(.removed(id: id, name: before))
        }
        lastObserved = current
        broadcaster.emit(batch)
    }

    // MARK: - Failure Surfacing

    /// Hands a failure that no command call is waiting on to ``onFailure`` —
    /// except a refusal the app's own termination raised, which nobody is
    /// told about: the app is on its way out.
    func report(_ failure: CommandError, on instance: VMInstance?) {
        guard failure != .terminating else {
            logger.log(
                .notice,
                "Not reporting a refusal on '\(instance?.name ?? "", privacy: .public)': the app is terminating"
            )
            return
        }
        onFailure?(failure, instance)
    }

    /// Reports the failure of an arrival nobody awaits, unless the config
    /// check is its report (``VMArrival/isReportedByTheCheck(_:)``); a cancel
    /// is no failure (``VMArrival/failure(for:)``).
    private func arrivalFailed(_ arrival: VMArrival, with error: any Error) {
        guard !arrival.isAwaited, !VMArrival.isReportedByTheCheck(error),
            let failure = arrival.failure(for: error)
        else { return }
        report(failure, on: nil)
    }
}

/// What a request is about, which decides the bundle reads under way it
/// waits on (``VMCommandCore/readsCanChange(_:)``).
package enum VMRequestSubject: Hashable, Sendable {
    /// Every VM: a listing, a smart group, a network's members.
    case everyVM
    /// The VMs a folder lists, by identifier.
    case members(Set<UUID>)
    /// The VM `selector` names.
    case vm(VMSelector)
}

/// A library row a verb can name: a VM, or an arrival still writing its
/// bundle. A bundle Kernova can't read has no case, so no verb can reach one.
@MainActor
enum AddressableEntry {
    case vm(VMInstance)
    case arriving(VMArrival)

    var id: UUID {
        switch self {
        case .vm(let instance): instance.id
        case .arriving(let arrival): arrival.id
        }
    }

    var name: String {
        switch self {
        case .vm(let instance): instance.name
        case .arriving(let arrival): arrival.name
        }
    }

    /// The VM, `nil` for an arrival.
    var vm: VMInstance? {
        if case .vm(let instance) = self { instance } else { nil }
    }
}

extension LibraryEntry {
    /// The row as a verb can name it, `nil` for a bundle that is no VM.
    var addressable: AddressableEntry? {
        switch self {
        case .vm(let instance): .vm(instance)
        case .arriving(let arrival): .arriving(arrival)
        case .unreadable, .pending: nil
        }
    }
}
