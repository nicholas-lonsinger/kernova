import Foundation
import KernovaCommandModel
import KernovaKit
import KernovaLogging

/// The AppKit adapter over ``VMCommandCore``: the sheets and alerts that gather
/// consent for a verb, the routing of a refused verb to the right surface, and
/// the inline-rename editing state.
///
/// It runs no verb itself. Each method here does three things and stops: show
/// the sheet if one is owed, call the core with explicit consent, and route
/// whatever ``CommandError`` comes back through ``present(_:failing:about:)``.
///
/// Owns the library and the core, routes ``VMLibrary/onFailure`` and the core's
/// own failures to the presenter, and forwards the library's reads so a view
/// controller holding a view model still sees one surface.
@MainActor
@Observable
package final class VMLibraryViewModel {
    nonisolated static let logger = KernovaLogger(subsystem: "app.kernova", category: "VMLibraryViewModel")

    // MARK: - Services

    /// Which VMs exist, and everything that keeps that set in step with disk.
    package let library: VMLibrary

    /// Every VM verb, headless, leaving any edit open in a control as it is:
    /// for what nobody in the app asked for — a read, Kernova's own
    /// bookkeeping, the launch and termination passes — and for the doors
    /// outside the app. A verb somebody in the app asked for takes ``verbs()``.
    package let commandsLeavingEditsOpen: VMCommandCore

    /// Saves every edit still open in one of the app's controls, through that
    /// control's own commit — a typed value not yet committed by Return, Tab
    /// or a click into another field.
    ///
    /// Set by the composition root. A toolbar button, a menu item or a key
    /// equivalent takes no focus, so nothing else commits such an edit before
    /// the verb it asks for reads the configuration — and an edit committed
    /// after the verb began meets the VM busy with it and is refused.
    @ObservationIgnored package var savePendingEdits: (() -> Void)?

    /// Every VM verb, for one somebody in the app asked for, once every edit
    /// still open in a control is saved (``savePendingEdits``) — so the verb
    /// acts on the configuration as the user last set it.
    package func verbs() -> VMCommandCore {
        savePendingEdits?()
        return commandsLeavingEditsOpen
    }

    package let storageService: any VMStorageProviding
    let lifecycle: VMLifecycleCoordinator

    /// Pauses running VMs for system sleep and resumes them on wake.
    ///
    /// Held rather than read: the sleep watcher it is handed is what drives
    /// it, and this is the composition root that owns its lifetime.
    private let sleepWake: VMSleepWakeCoordinator

    /// Watches the USB accessories macOS assigns to Kernova; `nil` when this
    /// process cannot pass accessories through at all.
    ///
    /// Held rather than read, for the reason ``sleepWake`` is.
    private let usbAccessories: USBAccessoryCoordinator?

    /// The preferences store this library session reads and writes.
    package let preferences: AppPreferences

    /// What this build's signature authorizes, as every surface that degrades
    /// without an entitlement reads it.
    package var entitlements: EntitlementService { library.entitlements }
    /// The named networks VMs join together.
    package var networks: VMNetworkDirectory { library.networks }

    // MARK: - Library Forwarding

    // Reads and library-level operations, forwarded verbatim so every existing
    // holder of a view model keeps working. Observation carries through the
    // computed accessors, which read the library's own stored properties.
    // Nothing here is a VM verb; each is documented on ``VMLibrary``.

    package var instances: [VMInstance] { library.instances }

    package var entries: [LibraryEntry] { library.entries }

    package var arrivals: [VMArrival] { library.arrivals }

    package var selectedID: UUID? { library.selectedID }

    package var selection: SidebarRowKey? {
        get { library.selection }
        set { library.selection = newValue }
    }

    package var sidebarOptions: SidebarViewOptions {
        get { library.sidebarOptions }
        set { library.sidebarOptions = newValue }
    }

    package var sidebarLayout: SidebarLayout { library.sidebarLayout }

    package var sidebarContext: SidebarLayout.Context { library.sidebarContext }

    package func reconcileSelection(with layout: SidebarLayout) { library.reconcileSelection(with: layout) }

    package func selectRevealing(_ id: UUID) { library.selectRevealing(id) }

    package var isRevealPending: Bool { library.isRevealPending }

    package func takePendingReveal() -> Bool { library.takePendingReveal() }

    package var selectedInstance: VMInstance? { library.selectedInstance }

    package var selectedEntry: LibraryEntry? { library.selectedEntry }

    package var hasLoadedLibrary: Bool { library.hasLoadedLibrary }

    package var hasUninterruptibleWork: Bool { library.hasUninterruptibleWork }

    package var quitMustWaitOut: Bool { library.quitMustWaitOut }

    package func beginTermination() { library.beginTermination() }

    /// ``VMLibrary/startLibrary()``, answering the VMs its read found marked
    /// to start automatically.
    @discardableResult
    package func startLibrary() async -> Set<UUID> { await library.startLibrary() }

    /// Abandons what a quit cannot wait out: the arrivals still writing
    /// (``VMLibrary/abandonArrivalsForTermination()``) and every VM's
    /// transfers (``VMInstance/abandonTransfersForTermination()``).
    package func abandonWorkForTermination() {
        library.abandonArrivalsForTermination()
        for instance in instances { instance.abandonTransfersForTermination() }
    }

    package func moveEntries(fromOffsets source: IndexSet, toOffset destination: Int) {
        library.moveEntries(fromOffsets: source, toOffset: destination)
    }

    package func vmNamesSharingMACAddress(with instance: VMInstance) -> [String] {
        library.macAddresses.vmNamesSharingMACAddress(with: instance)
    }

    /// The other VMs holding `instance`'s machine identity, in library order —
    /// whatever their MAC addresses.
    package func vmNamesSharingMachineIdentity(with instance: VMInstance) -> [String] {
        instances.filter { $0 !== instance && instance.sharesMachineIdentity(with: $0) }.map(\.name)
    }

    package func guestAddress(for instance: VMInstance) -> GuestAddressReading {
        library.guestAddresses.reading(for: instance)
    }

    // MARK: - Configuration Forwarding

    /// How an edit a surface asked for came out.
    package enum EditOutcome: Equatable {
        case applied
        /// Refused or unsaved; nothing changed, and the user has been told
        /// why.
        case refused
        /// The edit needs the user's consent first, which the caller gathers and
        /// then repeats the edit with the prompt's kind in its consent. Nothing
        /// is presented.
        case consentRequired(ConfirmationPrompt)
    }

    /// Applies `assignments` to `instance` through the configuration verb — the
    /// one path a surface's settings edit takes.
    @discardableResult
    package func setConfiguration(
        _ assignments: [ConfigurationEntry], on instance: VMInstance, consent: Consent = .none
    ) -> EditOutcome {
        do {
            try verbs().setConfiguration(
                .id(instance.id), assignments: assignments, consent: consent)
            return .applied
        } catch let error as CommandError {
            guard let requirement = error.stepRequirement, !requirement.routes.isEmpty else {
                return route(error, ofEditOn: instance, failing: .changeSettings(of: instance))
            }
            offerRoute(
                through: requirement, offering: error.offeredSteps, thenSetting: assignments, on: instance,
                consent: consent)
            return .refused
        } catch {
            return route(error, ofEditOn: instance, failing: .changeSettings(of: instance))
        }
    }

    /// Asks which route through an edit's step refusal to take, takes its
    /// steps, and makes the same edit again — a network change a running VM
    /// was refused over its MAC address, moved to a network of its own first.
    ///
    /// Asked after the refusal returns, since the edit that raised it answers
    /// synchronously; a refusal that could not be asked takes the error path.
    private func offerRoute(
        through requirement: StepRequirement, offering steps: [ErrorAlertStep],
        thenSetting assignments: [ConfigurationEntry], on instance: VMInstance, consent: Consent
    ) {
        Task {
            let action = FailedAction.changeSettings(of: instance)
            do {
                let route = try await askForRoute(
                    through: requirement, offering: steps, then: nil, failing: action, about: instance)
                for step in route.steps { try await verbs().take(step) }
            } catch is ConfirmationDeclined {
                return
            } catch {
                present(error, failing: action, about: .vm(instance))
                return
            }
            setConfiguration(assignments, on: instance, consent: consent)
        }
    }

    /// Deletes the network `id` identifies, first moving each VM set to join
    /// it to a network of its own — the route the delete's refusal names, then
    /// the delete again.
    ///
    /// The core offers that route only once every move in it passes its
    /// gates, and the moves and the delete run in one main-actor turn, so
    /// every VM moves and the network goes, or nothing changes; only a failed
    /// save can leave a move made.
    package func deleteNetwork(_ id: UUID) throws {
        do {
            try verbs().deleteNetwork(id.uuidString)
        } catch let error as CommandError {
            guard let route = error.stepRequirement?.routes.first,
                error.stepRequirement?.routes.count == 1
            else { throw error }
            let moves = try route.steps.map { step in
                guard case .setConfiguration(let vm, let assignments) = step else { throw error }
                return (vm, assignments)
            }
            for (vm, assignments) in moves {
                try verbs().setConfiguration(.id(vm.id), assignments: assignments, consent: .none)
            }
            try verbs().deleteNetwork(id.uuidString)
        }
    }

    /// Records where `instance`'s display opens, through the
    /// `display.preference` key, when that moves it.
    ///
    /// Kernova's own record of where the display went rather than an edit the
    /// user asked for: it saves no edit open in a field first, and a write
    /// that does not land is logged, never presented.
    package func recordDisplayPreference(
        _ preference: VMDisplayPreference, for instance: VMInstance
    ) {
        guard instance.hostState.displayPreference != preference else { return }
        do {
            try commandsLeavingEditsOpen.setConfiguration(
                .id(instance.id),
                assignments: [VMConfigurationKeyRegistry.displayPreference.assigning(preference.rawValue)],
                consent: .none)
        } catch {
            Self.logger.log(
                .notice,
                "Did not record the display preference of '\(instance.name, privacy: .public)': \(String(describing: error), privacy: .public)"
            )
        }
    }

    /// Records the screen `instance`'s display was last full screen on.
    ///
    /// Kernova's own bookkeeping rather than a user's edit, so it takes no key:
    /// a ``VMEditClasses/hostPresentation`` edit, which a VM whose state admits
    /// none leaves unrecorded.
    package func recordLastFullscreenDisplay(_ displayID: UInt32, for instance: VMInstance) {
        do {
            try instance.activity.edit(.hostPresentation) {
                library.updateHostState($0) { $0.lastFullscreenDisplayID = displayID }
            }
        } catch {
            Self.logger.log(
                .notice,
                "Did not record the fullscreen display of '\(instance.name, privacy: .public)': \(String(describing: error), privacy: .public)"
            )
        }
    }

    // MARK: - Command Forwarding

    // Headless reads and gates the UI enables its commands from, each
    // documented on ``VMCommandCore``.
    //
    // A read that resolves its VM refuses only with
    // ``CommandError/notFound(_:)``, which a sheet still up while its VM left
    // the library is the one way to reach: there is nothing for a user to act
    // on, so it reads as empty and is logged.

    /// Every per-VM capability predicate the AppKit surfaces read.
    package var capabilities: VMCapabilityCatalog { library.capabilities }

    /// What keeps this process, on this Mac, from passing a host USB accessory
    /// through to a guest, or `nil` when nothing does. Under a gap, a control
    /// that offers passthrough still shows, dimmed, saying the gap's
    /// ``USBAccessoryPassthrough/Gap/reason`` — the sentence every USB verb
    /// refuses with.
    package var usbPassthroughGap: USBAccessoryPassthrough.Gap? { library.usbPassthroughGap }

    package func snapshotSizes(for instance: VMInstance) async -> [UUID: SnapshotSize] {
        do {
            return try await commandsLeavingEditsOpen.snapshotSizes(of: .id(instance.id))
        } catch {
            Self.logger.log(
                .debug,
                "No snapshot sizes for '\(instance.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
            return [:]
        }
    }

    package func externalAttachments(for instance: VMInstance) async -> [ExternalAttachment] {
        do {
            return try await commandsLeavingEditsOpen.externalAttachments(of: .id(instance.id))
        } catch {
            Self.logger.log(
                .debug,
                "No external attachments for '\(instance.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
            return []
        }
    }

    package func sharingVMNames(
        forPath path: String, bookmark: Data?, excluding instance: VMInstance
    ) async -> [String] {
        do {
            return try await commandsLeavingEditsOpen.sharingVMNames(
                .id(instance.id), path: path, bookmark: bookmark)
        } catch {
            Self.logger.log(
                .debug,
                "No sharing names for '\(instance.name, privacy: .public)': \(error.localizedDescription, privacy: .public)"
            )
            return []
        }
    }

    // MARK: - Attachment Forwarding

    // The settings pane's Storage and Sharing categories, one forward per
    // verb, each documented on ``VMCommandCore``. The pane gathers the consent
    // a trashing removal asks for, so the storage and removable-media removals
    // arrive pre-confirmed; a share removal destroys nothing and asks none.

    package func attachStorageDisks(_ files: [PickedFile], to instance: VMInstance) {
        runEdit(.changeSettings(of: instance), on: instance) {
            try self.verbs().attachStorageDisks(.id(instance.id), paths: files)
        }
    }

    package func createStorageDisk(for instance: VMInstance, sizeInGB: Int) async {
        await run(.createDisk(for: instance), on: instance) {
            try await self.verbs().createStorageDisk(.id(instance.id), sizeInGB: sizeInGB)
        }
    }

    package func removeStorageDisk(_ disk: UUID, from instance: VMInstance, trashFile: Bool) async {
        await runEdit(.changeSettings(of: instance), on: instance) {
            try await self.verbs().removeStorageDisk(
                .id(instance.id), disk: disk, trashFile: trashFile,
                consent: Consent([.removeAttachment]))
        }
    }

    /// Renames a storage disk; an empty label is a no-op, since the inline
    /// field commits on end-editing whether or not the text changed. Throws
    /// what the rename was refused with (``renaming(on:_:)``).
    package func renameStorageDisk(_ disk: UUID, newLabel: String, on instance: VMInstance) throws {
        guard !NameRule.trimmed(newLabel).isEmpty else { return }
        try renaming(on: instance) {
            try self.verbs().renameStorageDisk(.id(instance.id), disk: disk, to: newLabel)
        }
    }

    package func setStorageDiskNotes(_ disk: UUID, notes: String, on instance: VMInstance) {
        runEdit(.changeSettings(of: instance), on: instance) {
            try self.verbs().setStorageDiskNotes(.id(instance.id), disk: disk, notes: notes)
        }
    }

    package func setStorageDiskReadOnly(_ disk: UUID, readOnly: Bool, on instance: VMInstance) {
        runEdit(.changeSettings(of: instance), on: instance) {
            try self.verbs().setStorageDiskReadOnly(
                .id(instance.id), disk: disk, readOnly: readOnly)
        }
    }

    package func reorderStorageDisks(_ order: [UUID], on instance: VMInstance) {
        runEdit(.changeSettings(of: instance), on: instance) {
            try self.verbs().reorderStorageDisks(.id(instance.id), order: order)
        }
    }

    package func attachRemovableMedia(_ files: [PickedFile], to instance: VMInstance) {
        runEdit(.changeSettings(of: instance), on: instance) {
            try self.verbs().attachRemovableMedia(.id(instance.id), paths: files)
        }
    }

    package func createRemovableMedia(
        for instance: VMInstance, sizeInGB: Int, destinationURL: URL
    ) async {
        await run(.createDisk(for: instance), on: instance) {
            try await self.verbs().createRemovableMedia(
                .id(instance.id), sizeInGB: sizeInGB, destinationURL: destinationURL)
        }
    }

    package func removeRemovableMedia(_ item: UUID, from instance: VMInstance, trashFile: Bool) async {
        await runEdit(.changeSettings(of: instance), on: instance) {
            try await self.verbs().removeRemovableMedia(
                .id(instance.id), item: item, trashFile: trashFile,
                consent: Consent([.removeAttachment]))
        }
    }

    package func ejectRemovableMedia(_ item: UUID, from instance: VMInstance) {
        runEdit(.changeSettings(of: instance), on: instance) {
            try self.verbs().ejectRemovableMedia(.id(instance.id), item: item)
        }
    }

    /// Renames a removable medium; an empty label is a no-op, as a storage
    /// disk's is. Throws what the rename was refused with
    /// (``renaming(on:_:)``).
    package func renameRemovableMedia(_ item: UUID, newLabel: String, on instance: VMInstance) throws {
        guard !NameRule.trimmed(newLabel).isEmpty else { return }
        try renaming(on: instance) {
            try self.verbs().renameRemovableMedia(.id(instance.id), item: item, to: newLabel)
        }
    }

    package func setRemovableMediaNotes(_ item: UUID, notes: String, on instance: VMInstance) {
        runEdit(.changeSettings(of: instance), on: instance) {
            try self.verbs().setRemovableMediaNotes(.id(instance.id), item: item, notes: notes)
        }
    }

    package func setRemovableMediaReadOnly(_ item: UUID, readOnly: Bool, on instance: VMInstance) {
        runEdit(.changeSettings(of: instance), on: instance) {
            try self.verbs().setRemovableMediaReadOnly(
                .id(instance.id), item: item, readOnly: readOnly)
        }
    }

    /// Wires what gets this sandboxed process read access to a path an
    /// out-of-process client named.
    ///
    /// Set rather than injected: the panel behind it has to bring the app
    /// forward, which only the residency controller can do.
    package func attachSourceAuthority(_ authority: any SandboxSourceAuthorizing) {
        commandsLeavingEditsOpen.sourceAuthority = authority
    }

    package func addSharedDirectories(_ files: [PickedFile], to instance: VMInstance) {
        runEdit(.changeSettings(of: instance), on: instance) {
            try self.verbs().addSharedDirectories(.id(instance.id), paths: files)
        }
    }

    package func removeSharedDirectory(_ directory: UUID, from instance: VMInstance) {
        runEdit(.changeSettings(of: instance), on: instance) {
            try self.verbs().removeSharedDirectory(.id(instance.id), directory: directory)
        }
    }

    package func setSharedDirectoryReadOnly(_ directory: UUID, readOnly: Bool, on instance: VMInstance) {
        runEdit(.changeSettings(of: instance), on: instance) {
            try self.verbs().setSharedDirectoryReadOnly(
                .id(instance.id), directory: directory, readOnly: readOnly)
        }
    }

    /// Cancels a guest setup from the confirmation `GuestSetupProgressViewController`
    /// already gathered, so this always calls the core pre-confirmed.
    package func cancelGuestSetup(_ instance: VMInstance) {
        do {
            try verbs().cancelGuestSetup(.id(instance.id), consent: Consent([.cancelGuestSetup]))
        } catch let error as CommandError {
            // Setup finishing between the button appearing and the click is a
            // normal race, not something to alert the user about.
            Self.logger.log(
                .notice,
                "Nothing to cancel for '\(instance.name, privacy: .public)': \(error.message(in: .log), privacy: .public)"
            )
        } catch {
            present(error, failing: .cancelSetup(instance), about: .vm(instance))
        }
    }

    // MARK: - State

    /// Whether the sidebar's guest-agent install nudge is turned off for every
    /// VM, overriding each VM's own `agentInstallNudgeDismissed` flag without
    /// touching it.
    ///
    /// The single write path for `AppPreferences.agentInstallPromptDisabled`,
    /// mirrored here because the sidebar and the VM Settings pane refresh from
    /// `withObservationTracking`, which a bare `UserDefaults` read never wakes.
    package var agentInstallPromptDisabled: Bool {
        didSet {
            guard agentInstallPromptDisabled != oldValue else { return }
            Self.logger.log(
                .notice,
                "Setting app-wide agent install prompt disabled=\(self.agentInstallPromptDisabled, privacy: .public)"
            )
            preferences.agentInstallPromptDisabled = agentInstallPromptDisabled
        }
    }

    /// Whether closing the last window (or a GUI-origin quit) leaves Kernova
    /// resident in the menu bar instead of quitting it.
    ///
    /// The single write path for `AppPreferences.keepInMenuBarOnQuit`, mirrored
    /// here because `AppDelegate` reconciles the status item and the activation
    /// policy from `withObservationTracking`, which a bare `UserDefaults` read
    /// never wakes.
    package var keepInMenuBarOnQuit: Bool {
        didSet {
            guard keepInMenuBarOnQuit != oldValue else { return }
            Self.logger.log(
                .notice,
                "Setting keep in menu bar=\(self.keepInMenuBarOnQuit, privacy: .public)"
            )
            preferences.keepInMenuBarOnQuit = keepInMenuBarOnQuit
        }
    }

    /// The reserved shortcuts the user turned off; every other one is on.
    ///
    /// The single write path for `AppPreferences.disabledReservedShortcuts`,
    /// mirrored here because the menu bar applies the shortcuts from
    /// `withObservationTracking`, which a bare `UserDefaults` read never wakes.
    package var disabledReservedShortcuts: Set<ReservedShortcut> {
        didSet {
            guard disabledReservedShortcuts != oldValue else { return }
            Self.logger.log(
                .notice,
                "Setting reserved shortcuts off=\(self.disabledReservedShortcuts.map(\.rawValue).sorted(), privacy: .public)"
            )
            preferences.disabledReservedShortcuts = disabledReservedShortcuts
        }
    }

    /// Turns `shortcut` on or off.
    package func setReservedShortcut(_ shortcut: ReservedShortcut, isOn: Bool) {
        if isOn {
            disabledReservedShortcuts.remove(shortcut)
        } else {
            disabledReservedShortcuts.insert(shortcut)
        }
    }

    /// Whether the user chose not to be asked the duplicate machine ID
    /// question — with Don't ask again on it, or its Reminders switch — so a
    /// bring-up beside a VM sharing its machine identity starts
    /// without asking while ``AppPreferences/allowsDuplicateMachineIDOverride``
    /// is on.
    ///
    /// The single write path for
    /// `AppPreferences.duplicateMachineIDQuestionDismissed`, mirrored here
    /// because the Reminders pane refreshes from `withObservationTracking`,
    /// which a bare `UserDefaults` read never wakes.
    package var duplicateMachineIDQuestionDismissed: Bool {
        didSet {
            guard duplicateMachineIDQuestionDismissed != oldValue else { return }
            Self.logger.log(
                .notice,
                "Setting duplicate machine ID question dismissed=\(self.duplicateMachineIDQuestionDismissed, privacy: .public)"
            )
            preferences.duplicateMachineIDQuestionDismissed = duplicateMachineIDQuestionDismissed
        }
    }

    /// Whether the user silenced the "still running in the menu bar" reminder
    /// a soft quit shows — with its own button, or its Reminders switch.
    ///
    /// The single write path for `AppPreferences.menuBarQuitReminderDismissed`,
    /// mirrored here because the Reminders pane refreshes from
    /// `withObservationTracking`, which a bare `UserDefaults` read never wakes.
    package var menuBarQuitReminderDismissed: Bool {
        didSet {
            guard menuBarQuitReminderDismissed != oldValue else { return }
            Self.logger.log(
                .notice,
                "Setting menu bar quit reminder dismissed=\(self.menuBarQuitReminderDismissed, privacy: .public)"
            )
            preferences.menuBarQuitReminderDismissed = menuBarQuitReminderDismissed
        }
    }

    /// Whether the user turned off the Ephemeral Mode settings notice — with
    /// Don't show again on the banner, or its Reminders switch.
    ///
    /// The single write path for
    /// `AppPreferences.ephemeralSettingsBannerDismissed`, mirrored here because
    /// the VM Settings pane and the Reminders pane refresh from
    /// `withObservationTracking`, which a bare `UserDefaults` read never wakes.
    package var ephemeralSettingsBannerDismissed: Bool {
        didSet {
            guard ephemeralSettingsBannerDismissed != oldValue else { return }
            Self.logger.log(
                .notice,
                "Setting Ephemeral Mode settings banner dismissed=\(self.ephemeralSettingsBannerDismissed, privacy: .public)"
            )
            preferences.ephemeralSettingsBannerDismissed = ephemeralSettingsBannerDismissed
        }
    }

    /// Where the alerts and sheets this view model raises are shown.
    ///
    /// Set by the composition root before the library's first read starts, so
    /// nothing raised by a launch goes unpresented; a request with no window to
    /// show on waits in the presenter.
    @ObservationIgnored package weak var presenter: (any VMLibraryPresenting)?

    /// The library window's own surfaces — the creation wizard and the inline
    /// guest display — attached by that window's detail pane.
    ///
    /// A config check or an inline focus asked for before one is attached — the
    /// library read starts in `applicationWillFinishLaunching`, ahead of any
    /// window — is held and delivered when one is.
    @ObservationIgnored package weak var libraryWindowPresenter: (any LibraryWindowPresenting)? {
        didSet {
            guard libraryWindowPresenter != nil else { return }
            if owesConfigCheck {
                owesConfigCheck = false
                onShowConfigCheck?(.automatic)
            }
            if let id = bufferedDisplayFocus {
                bufferedDisplayFocus = nil
                if let instance = instances.first(where: { $0.id == id }) {
                    libraryWindowPresenter?.focusGuestDisplay(for: instance)
                }
            }
        }
    }

    /// The VM an inline surface was asked for before any library window
    /// existed, focused when one attaches.
    @ObservationIgnored private var bufferedDisplayFocus: UUID?

    /// The one rename open: in the sidebar, on a VM's row or a group's
    /// header — held by the library (``VMLibrary/sidebarRename``), which ends
    /// it once the sidebar lists neither — or in the detail pane.
    package var activeRename: RenameTarget? {
        get { library.sidebarRename.map(RenameTarget.sidebar) ?? detailRenameID.map(RenameTarget.detail) }
        set {
            switch newValue {
            case .sidebar(let rename):
                detailRenameID = nil
                library.sidebarRename = rename
            case .detail(let id):
                library.sidebarRename = nil
                detailRenameID = id
            case nil:
                library.sidebarRename = nil
                detailRenameID = nil
            }
        }
    }

    /// The VM a rename in the detail pane is open on.
    private var detailRenameID: UUID?

    /// Asks for a VM's display window, for a verb that puts the display in
    /// front of the user.
    @ObservationIgnored package var onOpenDisplayWindow: ((VMInstance) -> Void)?

    /// Reports that a VM is coming up, and whether anyone asked for it in
    /// particular, so its display can be readied.
    ///
    /// What that costs on screen is the delegate's decision, taken from the
    /// app's own posture and that presence — a bring-up is not a request to
    /// look at the guest.
    @ObservationIgnored package var onReadyDisplay: ((VMInstance, VMBringUpPresence) -> Void)?

    /// Asks for the library window, for an inline surface with nowhere to land.
    ///
    /// The inline display lives inside the main window, so a verb surfacing one
    /// on a process that has never opened a window — an intent on the headless
    /// launch path — has to bring that window up first or do nothing at all.
    @ObservationIgnored package var onSurfaceLibrary: (() -> Void)?

    /// Asks for the app to be taken down, for the quit verb an automation door
    /// carries. The app delegate answers it with the same full quit the status
    /// item's Quit performs.
    @ObservationIgnored package var onRequestQuit: (() -> Void)?

    /// Asks for a VM's bundle to be selected in the Finder, for the verb that
    /// puts it there. The app delegate answers it with the Workspace call.
    @ObservationIgnored package var onRevealInFinder: ((VMInstance) -> Void)?

    /// Who asked for the config check window.
    package enum ConfigCheckRequest {
        /// The user — a menu, a context menu, a button — so Kernova comes
        /// forward with the window.
        case user
        /// A read that found a newly unreadable file, so the window comes up
        /// without taking focus from the app or window the user is in.
        case automatic
    }

    /// Asks for the config check window, which reads every config file afresh
    /// as it comes up.
    @ObservationIgnored package var onShowConfigCheck: ((ConfigCheckRequest) -> Void)?

    /// Asks for Kernova's Settings window on a destination.
    @ObservationIgnored package var onShowSettings: ((SettingsDestination) -> Void)?

    /// Puts Kernova's Settings window in front of the user on `destination`.
    package func showSettings(at destination: SettingsDestination) {
        onShowSettings?(destination)
    }

    /// Whether a read found a config file it can't read while no library
    /// window was attached: the check comes up when one is.
    @ObservationIgnored private var owesConfigCheck = false

    /// Puts the config check in front of the user — File > Check Config
    /// Files…, and every surface that offers the same.
    package func showConfigCheck() {
        onShowConfigCheck?(.user)
    }

    package func checkConfigFiles() async throws -> ConfigFileCheck {
        try await library.checkConfigFiles()
    }

    package func useDefaults(in files: [UnreadableConfigFile]) async -> [VMLibrary.ConfigFileRepairFailure] {
        await library.useDefaults(in: files)
    }

    /// The folder the library's config files sit under — the VMs folder and
    /// `Networks.json` both — which the check writes their paths relative to;
    /// `nil` when it cannot be resolved.
    package var libraryDirectory: URL? {
        try? storageService.vmsDirectory.deletingLastPathComponent()
    }

    /// Moves the bundle `bundle` was read from to the Trash, whole, telling
    /// the user when the Trash turns it down.
    package func moveToTrash(_ bundle: UnreadableVM) async {
        do {
            try await library.moveToTrash(bundle)
        } catch {
            Self.logger.log(
                .error,
                "Couldn't move \(bundle.bundleURL.lastPathComponent, privacy: .public) to the Trash: \(error.localizedDescription, privacy: .public)"
            )
            present(
                error, failing: .delete(bundle.bundleURL.lastPathComponent, permanently: false),
                about: .library)
        }
    }

    /// Measures the window or screen a starting VM's display will occupy, for
    /// `displaySizesToWindow` — `nil` when it can't be measured, and the VM
    /// then boots at its persisted resolution. The window layer sets it: only
    /// it knows which window or screen a VM's `displayPreference` resolves to.
    @ObservationIgnored package var displayBootSurface: ((VMInstance) -> DisplayBootSurface?)?

    /// The host notifications the library and its surfaces observe.
    @ObservationIgnored package let hostNotifications: HostNotifications

    /// Reads a restore image already on disk, for the creation wizard.
    @ObservationIgnored private let localImageInspector: any LocalRestoreImageInspecting

    /// A creation wizard over this library's Virtualization host and
    /// restore-image lookups, downloading to the folder its installs do, whose
    /// new VM's name is none its VMs go by.
    package func makeCreationViewModel() -> VMCreationViewModel {
        VMCreationViewModel(
            host: library.virtualizationHost, localImageInspector: localImageInspector,
            ipswService: lifecycle.ipswService,
            downloadsDirectory: lifecycle.downloadsDirectory,
            takenNames: { [library] in library.names(excluding: nil) })
    }

    // MARK: - Initialization

    /// A collaborator over the user's own state — the VMs directory, the
    /// defaults domain, the Trash, the Downloads folder, the host's vmnet
    /// networks and their store, its ARP table, the signature's entitlements,
    /// the host's notifications and its pasteboard, the app bundle's products
    /// and the disk images made from them — takes no default: a test process
    /// runs unsandboxed in the developer's real home, with a signature of its
    /// own, so a default would hand that state to every test that left it
    /// out. Nor does one the
    /// Virtualization engine makes — the host's answers, the bundle machine
    /// files, the restore-image lookups, the removable-media devices, the
    /// bridged interfaces — which the core cannot build. `KernovaApp`
    /// supplies each.
    package init(
        storageService: any VMStorageProviding,
        diskImageService: any DiskImageProviding,
        machineFiles: any VMBundleMachineFileWorking,
        virtualizationHost: any VirtualizationHostProviding,
        virtualizationService: any VirtualizationProviding,
        installService: any MacOSInstallProviding,
        ipswService: any IPSWProviding,
        localImageInspector: any LocalRestoreImageInspecting,
        removableMediaDeviceService: any RemovableMediaAttaching,
        bridgedInterfaces: any BridgedInterfaceProviding,
        // Supplied by `KernovaApp`, the one caller that should claim the
        // user's accessories — registering the listener is a side effect on
        // the whole process, and a default would hand it to every test that
        // builds a view model for something else entirely.
        usbAccessoryPassthrough: USBAccessoryPassthrough = .unavailable(.needsEntitlement),
        // Supplied by `KernovaApp` for the reason `usbAccessoryPassthrough` is:
        // the power registration is a side effect on the whole process.
        systemSleep: SystemSleepWatcher? = nil,
        linuxImageResolveService: any LinuxImageResolving = LinuxImageResolveService(),
        downloadService: any Downloading = DownloadService(),
        fileSystem: any FileSystemOperating,
        downloadsDirectory: URL,
        preferences: AppPreferences,
        vmnetNetworks: VmnetNetworkService,
        arpTable: any ARPTableReading,
        entitlements: EntitlementService,
        networks: VMNetworkDirectory = VMNetworkDirectory(fileURL: nil),
        organization: VMOrganizationDirectory = VMOrganizationDirectory(fileURL: nil),
        hostNotifications: HostNotifications,
        hostPasteboard: any ClipboardPasteboard,
        bundleProducts: AppBundleProducts
    ) {
        self.storageService = storageService
        self.localImageInspector = localImageInspector
        self.hostNotifications = hostNotifications
        self.preferences = preferences
        self.agentInstallPromptDisabled = preferences.agentInstallPromptDisabled
        self.keepInMenuBarOnQuit = preferences.keepInMenuBarOnQuit
        self.disabledReservedShortcuts = preferences.disabledReservedShortcuts
        self.duplicateMachineIDQuestionDismissed = preferences.duplicateMachineIDQuestionDismissed
        self.menuBarQuitReminderDismissed = preferences.menuBarQuitReminderDismissed
        self.ephemeralSettingsBannerDismissed = preferences.ephemeralSettingsBannerDismissed
        let lifecycle = VMLifecycleCoordinator(
            virtualizationService: virtualizationService,
            installService: installService,
            ipswService: ipswService,
            removableMediaDeviceService: removableMediaDeviceService,
            usbAccessoryPassthrough: usbAccessoryPassthrough,
            linuxImageResolveService: linuxImageResolveService,
            downloadService: downloadService,
            fileSystem: fileSystem,
            downloadsDirectory: downloadsDirectory
        )
        self.lifecycle = lifecycle
        let library = VMLibrary(
            storageService: storageService,
            machineFiles: machineFiles,
            lifecycle: lifecycle,
            preferences: preferences,
            vmnetNetworks: vmnetNetworks,
            arpTable: arpTable,
            entitlements: entitlements,
            networks: networks,
            organization: organization,
            virtualizationHost: virtualizationHost,
            bridgedInterfaces: bridgedInterfaces,
            appActivation: hostNotifications.appDidBecomeActive,
            hostPasteboard: hostPasteboard,
            bundleProducts: bundleProducts
        )
        self.library = library
        let sleepWake = VMSleepWakeCoordinator(
            lifecycle: lifecycle, roster: library, systemSleep: systemSleep)
        self.sleepWake = sleepWake
        let usbAccessories = USBAccessoryCoordinator(
            lifecycle: lifecycle, library: library)
        self.usbAccessories = usbAccessories
        let commands = VMCommandCore(
            library: library,
            lifecycle: lifecycle,
            storageService: storageService,
            diskImageService: diskImageService,
            fileSystem: fileSystem,
            preferences: preferences
        )
        self.commandsLeavingEditsOpen = commands

        library.onFailure = { [weak self] title, message, subject in
            self?.surfaceError(message, title: title, about: subject)
        }
        library.onUnreadableFilesFound = { [weak self] in
            guard let self else { return }
            guard self.libraryWindowPresenter != nil else {
                self.owesConfigCheck = true
                return
            }
            self.onShowConfigCheck?(.automatic)
        }
        // Each of its failures names every VM it is about.
        sleepWake.onFailure = { [weak self] action, error in
            self?.present(error, failing: action, about: .library)
        }
        // The same routing a call site gets, so a failure nobody awaited still
        // reaches the sheet or the recovery alert its type asks for.
        commands.onFailure = { [weak self] failure, action, instance in
            self?.present(failure, failing: action, about: instance.map(AlertSubject.vm) ?? .library)
        }
        commands.surfaceDisplay = { [weak self] instance in
            self?.surfaceDisplay(for: instance)
        }
        // Straight through: what a bring-up puts on screen is decided from the
        // app's own posture, which only the delegate can read.
        commands.readyDisplay = { [weak self] instance, presence in
            self?.onReadyDisplay?(instance, presence)
        }
        commands.revealInLibrary = { [weak self] id in
            self?.revealInLibrary(id)
        }
        commands.revealInFinder = { [weak self] instance in
            self?.onRevealInFinder?(instance)
        }
        commands.requestQuit = { [weak self] in
            self?.onRequestQuit?()
        }
        commands.displayBootSurface = { [weak self] instance in
            self?.displayBootSurface?(instance)
        }
        commands.usbAccessoryPairings = usbAccessories
        library.onSessionStarted = { [weak usbAccessories] instance in
            usbAccessories?.sessionStarted(instance) ?? []
        }
        usbAccessories?.onPairingNeeded = { [weak self] request in
            self?.presentUSBAccessoryPairing(request)
        }
    }

    // MARK: - USB Accessory Pairing

    /// Asks which guest a newly assigned accessory should go to, and runs the
    /// attach the answer stands for.
    ///
    /// The answer goes back through ``attachUSBAccessory(_:to:)`` rather than
    /// writing anything here: the pairing is created by the attach verb, on
    /// every surface, so the prompt has one less thing to keep in step.
    private func presentUSBAccessoryPairing(_ request: USBAccessoryPairingRequest) {
        guard let presenter else {
            Self.logger.log(
                .notice,
                "Holding a USB accessory for the host: no surface is attached to ask which virtual machine should take it"
            )
            request.answer(nil)
            return
        }
        presenter.presentUSBAccessoryPairing(
            USBAccessoryPairingRequest(
                id: request.id, accessory: request.accessory, candidates: request.candidates,
                answer: { [weak self] instance in
                    request.answer(instance)
                    guard let instance else { return }
                    self?.attachUSBAccessory(request.accessory.registryID, to: instance)
                }))
    }

    /// Drops one remembered accessory from `instance`, so it stays with the Mac
    /// next time it is plugged in.
    ///
    /// Not through ``runEdit(_:on:_:)``: that logs an operation failure and says
    /// nothing, which is right for an attachment edit a live guest refused and
    /// wrong here. A write that did not reach the bundle takes the row off the
    /// list while the rule stays on disk, so the accessory goes back to this VM
    /// at the next launch — the user has to be told, or the list is lying.
    package func forgetUSBAccessory(key: String, on instance: VMInstance) {
        do {
            try verbs().forgetUSBPairing(.id(instance.id), key: key)
        } catch {
            present(error, failing: .changeSettings(of: instance), about: .vm(instance))
        }
    }

    // MARK: - Create

    /// Registers the row a wizard's VM will fill and spawns the bundle write,
    /// optionally auto-starting the VM once it lands.
    ///
    /// The pre-write refusal is thrown rather than presented so the wizard host
    /// can show it on the wizard's own sheet and keep it open for a retry — two
    /// sheets on one window contend, and the sheet is still up at this point. A
    /// failure of the write itself arrives after the sheet is gone, and reaches
    /// the user through ``VMCommandCore/onFailure``.
    package func createVM(from wizard: VMCreationViewModel) throws {
        try verbs().create(
            configuration: wizard.buildConfiguration(),
            diskSizeInGB: wizard.diskSizeInGB,
            startAfterCreate: wizard.startAfterCreate,
            guestAccountPassword: wizard.guestAccountPasswordForCreate)
    }

    // MARK: - Lifecycle

    /// Puts the surface ``VMCapabilityCatalog/revealSurface(for:)`` names on
    /// screen, and adds the inline keyboard focus the library case owes.
    ///
    /// The library is asked for whether or not a window already exists: the
    /// inline display *is* part of the library window, so one buried behind
    /// another app, miniaturized, or never created has surfaced nothing — and
    /// `focusGuestDisplay` only moves the first responder, which nobody can see.
    private func surfaceDisplay(for instance: VMInstance) {
        switch capabilities.revealSurface(for: instance) {
        case .displayWindow:
            onOpenDisplayWindow?(instance)
        case .library:
            revealInLibrary(instance.id)
            focusInlineDisplay(for: instance)
        }
    }

    /// Selects the VM and puts the keyboard in its inline guest display — what
    /// an in-app bring-up gesture asks for beyond the verb itself.
    ///
    /// A pop-out or fullscreen VM is left alone: its window is opened by the
    /// bring-up's own readying, and a gesture in the library is not a request
    /// to be taken to another window.
    private func focusInlineDisplay(for instance: VMInstance) {
        guard instance.hostState.displayPreference == .inline else { return }
        selectRevealing(instance.id)
        deliverInlineFocus(to: instance)
    }

    /// Moves the first responder into the selected VM's inline display, holding
    /// the ask until a window exists to move it in.
    private func deliverInlineFocus(to instance: VMInstance) {
        guard let libraryWindowPresenter else {
            // No library window has ever been created, so there is no inline
            // display to focus yet. The one just asked for focuses when it
            // attaches.
            bufferedDisplayFocus = instance.id
            return
        }
        libraryWindowPresenter.focusGuestDisplay(for: instance)
    }

    /// Selects the row, dropping any sidebar filter that hides it, and asks for
    /// the library window — what a reveal lands on
    /// when there is no display to surface.
    private func revealInLibrary(_ id: UUID) {
        selectRevealing(id)
        onSurfaceLibrary?()
    }

    /// The door every in-app start gesture funnels through: the verb, plus the
    /// look at the guest the gesture also asked for.
    ///
    /// Every caller is somebody in the library clicking Start — the toolbar,
    /// the menus, the sidebar's context menu, the display window's Resume — so
    /// the VM becomes the selected one and the keyboard lands in its display,
    /// ahead of the boot rather than at the end of it. A start arriving from
    /// anywhere else goes through ``VMCommandCore`` and moves nothing.
    package func start(_ instance: VMInstance, bootIntoRecovery: Bool = false) async {
        focusInlineDisplay(for: instance)
        await runAsking(.start(instance), on: instance, then: .start) { consent in
            try await self.verbs().start(
                .id(instance.id), recovery: bootIntoRecovery, consent: consent)
        }
    }

    /// Confirmed action of the start-failed alert: the removal it offered, then
    /// the Start the user was reaching for.
    ///
    /// A refused removal surfaces and ends it there: the click consented to the
    /// removal alone.
    ///
    /// Alerts are serialized, so this click can land long after the VM was
    /// deleted. Neither half runs then, and nothing is put on screen about it.
    package func removeStartFailedAttachmentAndStart(
        _ failure: StartFailedAttachment, on instance: VMInstance
    ) async {
        guard instances.contains(where: { $0 === instance }) else {
            Self.logger.log(
                .debug,
                "Start-failed recovery for '\(instance.name, privacy: .public)' arrived after it left the library"
            )
            return
        }
        do {
            try await verbs().removeStartFailedAttachment(
                .id(instance.id), attachment: failure)
        } catch {
            present(error, failing: .removeAttachment(failure.label, from: instance), about: .vm(instance))
            return
        }
        await start(instance)
    }

    /// What a user walking away from the account question raises, so the door
    /// that asked can tell it from a refusal worth an alert.
    private struct GuestAccountPromptDismissed: Error {}

    /// What a user declining a confirmation raises, for the same reason.
    private struct ConfirmationDeclined: Error {}

    /// Runs `verb`, taking `action` on `instance`, through
    /// ``VMConsentPolicy/run(prompting:choosingRoute:taking:_:)`` and, inside
    /// it, ``VMConsentPolicy/runGatheringGuestAccount(prompting:_:)``, asking
    /// on screen for each consent, the route through a step refusal — each
    /// button naming the route and then `refused`, or the start a route ends
    /// with — and the account it refuses without. A route ending in a start
    /// runs that start in place of `verb`.
    ///
    /// Asking is the door's job and deciding is the verb's: this presents the
    /// questions and hands each answer to the verbs, writing nothing itself;
    /// a route's steps are each a verb of their own. A verb that refuses
    /// nothing never shows one.
    ///
    /// A declined question ends the verb with nothing on screen — the user just
    /// said no to it. A question that could not be asked leaves its refusal
    /// standing, and that refusal takes the ordinary error surface like every
    /// other, queued behind whatever is on screen.
    ///
    /// Answers whether the verb ran.
    @discardableResult
    private func runAsking(
        _ action: FailedAction, on instance: VMInstance, then refused: VMVerb?,
        _ verb: (Consent) async throws -> Void
    ) async -> Bool {
        do {
            try await VMConsentPolicy.run(
                prompting: { try await self.askToConfirm($0, about: instance) },
                choosingRoute: {
                    try await self.askForRoute(
                        through: $0, offering: $1, then: refused, failing: action, about: instance)
                },
                taking: { try await self.verbs().take($0) }
            ) { consent, ending in
                try await VMConsentPolicy.runGatheringGuestAccount(
                    prompting: { try await self.askForGuestAccount($0) },
                    {
                        switch ending {
                        case .refusedVerb:
                            try await verb(consent)
                        case .start(let vm):
                            try await self.verbs().start(.id(vm.id), recovery: false, consent: consent)
                        }
                    })
            }
            return true
        } catch is GuestAccountPromptDismissed {
            Self.logger.log(
                .notice,
                "Start of '\(instance.name, privacy: .public)' cancelled at the account password"
            )
        } catch is ConfirmationDeclined {
            Self.logger.log(
                .notice,
                "'\(instance.name, privacy: .public)': the user declined the confirmation it asked for"
            )
        } catch {
            present(error, failing: action, about: .vm(instance))
        }
        return false
    }

    /// Puts a confirmation a verb on `instance` raised on screen and waits for
    /// the user's answer.
    ///
    /// - Throws: ``ConfirmationDeclined`` when the user walked away, and the
    ///   refusal itself when it could not be asked.
    private func askToConfirm(_ prompt: ConfirmationPrompt, about instance: VMInstance) async throws {
        guard let presenter else { throw CommandError.confirmationRequired(prompt) }
        let offersDontAskAgain = prompt.kind == .startBesideSharedMachineIdentity
        let answer = await withCheckedContinuation { continuation in
            presenter.presentConfirmationRequest(
                ConfirmationRequest(
                    instance: instance, prompt: prompt, offersDontAskAgain: offersDontAskAgain,
                    answer: { continuation.resume(returning: $0) }))
        }
        switch answer {
        case .answered(.confirm(let dontAskAgain)):
            if dontAskAgain, offersDontAskAgain {
                duplicateMachineIDQuestionDismissed = true
            }
        case .answered(.decline): throw ConfirmationDeclined()
        case .unasked: throw CommandError.confirmationRequired(prompt)
        }
    }

    /// Puts the routes a step refusal a verb taking `action` on `instance`
    /// raised names on screen, with the `steps` it offers besides them,
    /// headed as `action`, and waits for the user's choice.
    ///
    /// - Throws: ``ConfirmationDeclined`` when the user walked away — a step
    ///   taken instead included — and the refusal itself when it could not be
    ///   asked.
    private func askForRoute(
        through requirement: StepRequirement, offering steps: [ErrorAlertStep], then refused: VMVerb?,
        failing action: FailedAction, about instance: VMInstance
    ) async throws -> StepRoute {
        guard let presenter else { throw CommandError.stepRequired(requirement, offering: steps) }
        let answer = await withCheckedContinuation { continuation in
            presenter.presentStepRoutes(
                StepRouteRequest(
                    instance: instance, title: action.heading, requirement: requirement, steps: steps,
                    verbTitle: refused.flatMap(VMVerbVocabulary.app.name(of:)),
                    answer: { continuation.resume(returning: $0) }))
        }
        switch answer {
        case .answered(let route?): return route
        case .answered(nil): throw ConfirmationDeclined()
        case .unasked: throw CommandError.stepRequired(requirement, offering: steps)
        }
    }

    /// Puts the account question on screen and supplies the one answer it gives.
    ///
    /// - Throws: ``GuestAccountPromptDismissed`` when the user walked away, the
    ///   refusal itself when it could not be asked, and whatever the verb that
    ///   takes the answer refuses with.
    private func askForGuestAccount(_ prompt: GuestAccountPrompt) async throws {
        guard let presenter else { throw CommandError.guestAccountPasswordRequired(prompt) }
        let answer = await withCheckedContinuation { continuation in
            presenter.presentGuestAccountPassword(
                GuestAccountPasswordRequest(
                    prompt: prompt, answer: { continuation.resume(returning: $0) }))
        }
        switch answer {
        case .answered(.password(let password)):
            try verbs().provideGuestAccountPassword(.id(prompt.vm.id), password: password)
        case .answered(.skip):
            try verbs().skipGuestAccount(.id(prompt.vm.id))
        case .answered(.cancelled):
            throw GuestAccountPromptDismissed()
        case .unasked:
            throw CommandError.guestAccountPasswordRequired(prompt)
        }
    }

    /// A graceful stop, or — for a live-paused guest, which cannot take one —
    /// the sheet offering Resume and Stop or Force Stop.
    ///
    /// The pause is read in the same main-actor turn the core reads it in
    /// before refusing, so the two cannot disagree.
    package func stop(_ instance: VMInstance) async {
        guard !instance.lifecycle.guestIsPaused else {
            presenter?.presentStopPaused(for: instance)
            return
        }
        await run(.stop(instance), on: instance) {
            try await self.verbs().stop(
                .id(instance.id), disposition: .graceful, consent: .none, timeout: nil)
        }
    }

    /// Resumes a paused VM, then requests a graceful shutdown — the stop-paused
    /// sheet's default action, as two verbs. The resume asks what any resume
    /// asks, and a resume that does not happen stops nothing.
    package func resumeAndStop(_ instance: VMInstance) async {
        let resumed = await runAsking(.resume(instance), on: instance, then: .resume) { consent in
            try await self.verbs().resume(.id(instance.id), consent: consent)
        }
        guard resumed else { return }
        await run(.stop(instance), on: instance) {
            try await self.verbs().stop(
                .id(instance.id), disposition: .graceful, consent: .none, timeout: nil)
        }
    }

    /// The restart verb every other door runs, asking on screen for what it
    /// refuses without — the account a guest is still owed, a shared machine
    /// identity. A live-paused guest is resumed by the verb itself.
    package func restart(_ instance: VMInstance) async {
        await restart(instance, disposition: .graceful)
    }

    /// Restarts the guest through a shutdown that does not wait for apps,
    /// putting the confirmation the verb asks on every use on screen first.
    package func restartAnyway(_ instance: VMInstance) async {
        await restart(instance, disposition: .anyway)
    }

    /// Terminates the guest and starts it again, putting the confirmation the
    /// verb asks on every use on screen first.
    package func forceRestart(_ instance: VMInstance) async {
        await restart(instance, disposition: .force)
    }

    /// A restart something later withdrew ends quietly: someone asked for
    /// that after this restart — another end of the session, or Cancel
    /// Restart — so the VM is where they last asked it to be, and the
    /// withdrawal is in the log (``VMActivity``'s withdrawal).
    private func restart(_ instance: VMInstance, disposition: StopDisposition) async {
        await runAsking(.restart(instance), on: instance, then: .restart) { consent in
            do {
                try await self.verbs().restart(
                    .id(instance.id), disposition: disposition, timeout: nil, consent: consent)
            } catch CommandError.restartWithdrawn {
                return
            }
        }
    }

    /// Withdraws the restart `instance` owes to its session's end, sending its
    /// guest nothing, putting on screen first the confirmation an Ephemeral
    /// Mode VM asks.
    package func cancelRestart(_ instance: VMInstance) async {
        await runAsking(.cancelRestart(instance), on: instance, then: nil) { consent in
            try self.verbs().cancelRestart(.id(instance.id), consent: consent)
        }
    }

    /// Cancel Restart with its confirmation given — the queued question's
    /// answer (``VMLibraryPresenting/presentCancelRestart(_:for:)``).
    package func cancelRestartConfirmed(_ instance: VMInstance) {
        runSync(.cancelRestart(instance), on: instance) {
            try self.verbs().cancelRestart(.id(instance.id), consent: Consent([.cancelRestart]))
        }
    }

    package func forceStop(_ instance: VMInstance) async {
        await run(.stop(instance), on: instance) {
            try await self.verbs().stop(
                .id(instance.id), disposition: .force, consent: Consent([.forceStop]), timeout: nil)
        }
    }

    /// Shuts the guest down without waiting for apps, putting the confirmation
    /// the verb asks on every use on screen first.
    package func stopAnyway(_ instance: VMInstance) async {
        await runAsking(.stop(instance), on: instance, then: nil) { consent in
            try await self.verbs().stop(
                .id(instance.id), disposition: .anyway, consent: consent, timeout: nil)
        }
    }

    /// Opens the Force Stop / Discard Saved State confirmation.
    package func requestForceStop(_ instance: VMInstance) {
        presenter?.presentForceStop(for: instance)
    }

    /// Opens the confirmation for booting a stopped macOS guest into macOS
    /// Recovery.
    package func requestStartInRecovery(_ instance: VMInstance) {
        presenter?.presentRecoveryBoot(for: instance)
    }

    package func pause(_ instance: VMInstance) async {
        await run(.pause(instance), on: instance) { try await self.verbs().pause(.id(instance.id)) }
    }

    /// The resume half of the in-app door, surfacing what ``start(_:bootIntoRecovery:)``
    /// surfaces for the same reason.
    package func resume(_ instance: VMInstance) async {
        focusInlineDisplay(for: instance)
        await runAsking(.resume(instance), on: instance, then: .resume) { consent in
            try await self.verbs().resume(.id(instance.id), consent: consent)
        }
    }

    package func save(_ instance: VMInstance) async {
        await run(.suspend(instance), on: instance) { try await self.verbs().suspend(.id(instance.id)) }
    }

    /// Suspends a VM for the termination save pass, throwing on failure.
    package func saveForTermination(_ instance: VMInstance) async throws {
        try await commandsLeavingEditsOpen.suspend(instance, origin: .terminationSave)
    }

    /// Force-stops a VM, throwing on failure — the termination save pass's
    /// fallback for a save that failed and left the guest live.
    package func tryForceStop(_ instance: VMInstance) async throws {
        try await commandsLeavingEditsOpen.stop(
            .id(instance.id), disposition: .force, consent: Consent([.forceStop]), timeout: nil)
    }

    // MARK: - Snapshots

    /// Opens the Take Snapshot sheet.
    package func requestTakeSnapshot(_ instance: VMInstance, for purpose: TakeSnapshotPurpose = .restorePoint) {
        guard capabilities.isAvailable(.takeSnapshot, on: instance) else { return }
        presenter?.presentTakeSnapshotSheet(for: instance, purpose: purpose)
    }

    /// Captures a snapshot from the Take Snapshot sheet's confirm; for an
    /// Ephemeral baseline, the capture also turns the mode on with it.
    ///
    /// The returned Task lets tests await the capture.
    @discardableResult
    package func takeSnapshot(
        _ instance: VMInstance, name: String, notes: String = "",
        for purpose: TakeSnapshotPurpose = .restorePoint
    ) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            await self.run(.takeSnapshot(of: instance), on: instance) {
                _ = try await self.verbs().takeSnapshot(
                    .id(instance.id), name: name, notes: notes,
                    asEphemeralBaseline: purpose == .ephemeralBaseline)
            }
        }
    }

    /// Opens the revert confirmation.
    package func requestRevert(_ instance: VMInstance, to snapshot: VMSnapshot) {
        guard capabilities.isAvailable(.revertToSnapshot, on: instance) else { return }
        presenter?.presentRevertSnapshot(snapshot, for: instance)
    }

    /// Passes a host USB accessory through to `instance`'s guest.
    ///
    /// No confirmation: the user already consented to Kernova holding this
    /// accessory in Apple's *Virtual Machine Accessories* menu, and a detach is
    /// one action away.
    package func attachUSBAccessory(_ registryID: UInt64, to instance: VMInstance) {
        guard capabilities.isAvailable(.editUSBAccessories, on: instance) else { return }
        Task {
            await run(.attachUSBAccessory(to: instance), on: instance) {
                try await self.verbs().attachUSBAccessory(
                    .id(instance.id), accessory: registryID)
            }
        }
    }

    /// Takes a passed-through accessory back off `instance`'s guest.
    package func detachUSBAccessory(deviceID: UUID, from instance: VMInstance) {
        guard capabilities.isAvailable(.editUSBAccessories, on: instance) else { return }
        Task {
            await run(.detachUSBAccessory(from: instance), on: instance) {
                try await self.verbs().detachUSBAccessory(.id(instance.id), device: deviceID)
            }
        }
    }

    /// Reverts to `snapshot`, first taking a snapshot of the current state
    /// when `takingSnapshotFirst` — the revert confirmation's two actions,
    /// which already gave the revert's own consent.
    ///
    /// Two verbs: a capture that fails reverts nothing, and the capture sits
    /// outside the revert's own questions, so a revert asked again never
    /// captures twice.
    package func revert(
        _ instance: VMInstance, to snapshot: VMSnapshot, takingSnapshotFirst: Bool = false
    ) async {
        if takingSnapshotFirst {
            do {
                try await verbs().takeSnapshot(.id(instance.id), name: "", notes: "", asEphemeralBaseline: false)
            } catch {
                present(error, failing: .takeSnapshot(of: instance), about: .vm(instance))
                return
            }
        }
        await runAsking(.revert(instance, to: snapshot.name), on: instance, then: nil) { consent in
            try await self.verbs().revertToSnapshot(
                .id(instance.id), snapshot: snapshot.id,
                consent: consent.adding(.revertToSnapshot))
        }
    }

    /// Opens the delete-snapshot confirmation.
    package func requestDeleteSnapshot(_ instance: VMInstance, snapshot: VMSnapshot) {
        guard capabilities.isAvailable(.deleteSnapshot, on: instance) else {
            Self.logger.log(
                .notice,
                "Refusing to delete snapshot '\(snapshot.name, privacy: .public)': '\(instance.name, privacy: .public)' does not offer a delete now"
            )
            return
        }
        presenter?.presentDeleteSnapshot(snapshot, for: instance)
    }

    /// Trashes a snapshot's captured files and drops it from the manifest —
    /// first turning Ephemeral Mode off when `turningOffEphemeralMode`, the
    /// confirmation the user answered having been the baseline's.
    ///
    /// Two steps through the verbs every other surface takes, in this order:
    /// the configuration write that turns the mode off, then the delete. A
    /// write that does not land deletes nothing, and a delete that fails leaves
    /// the mode off with the snapshot listed. A delete refused because the
    /// snapshot became the baseline while a plain confirmation was up asks
    /// again with the baseline's confirmation.
    ///
    /// The returned Task lets tests await the trash.
    @discardableResult
    package func deleteSnapshot(
        _ instance: VMInstance, snapshot: VMSnapshot, turningOffEphemeralMode: Bool
    ) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            if turningOffEphemeralMode {
                let off = self.setConfiguration(
                    [VMConfigurationKeyRegistry.ephemeral.assigning(false)], on: instance)
                guard off == .applied else { return }
            }
            do {
                try await self.verbs().deleteSnapshot(
                    .id(instance.id), snapshot: snapshot.id, consent: Consent([.deleteSnapshot]))
            } catch {
                guard instance.isEphemeralBaseline(snapshot) else {
                    self.present(error, failing: .deleteSnapshot(snapshot.name), about: .vm(instance))
                    return
                }
                self.presenter?.presentDeleteSnapshot(snapshot, for: instance)
            }
        }
    }

    /// Renames a snapshot; an empty or unchanged name is a no-op, since the
    /// inline field commits on end-editing whether or not the text changed.
    /// Throws what the rename was refused with, a failed write of the
    /// snapshot list included, which nothing else reports.
    package func renameSnapshot(_ snapshot: VMSnapshot, newName: String, on instance: VMInstance) throws {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != snapshot.name else { return }
        try verbs().renameSnapshot(.id(instance.id), snapshot: snapshot.id, to: newName)
    }

    /// Replaces a snapshot's note; an unchanged value is a no-op.
    package func setSnapshotNotes(_ snapshot: VMSnapshot, notes: String, on instance: VMInstance) {
        runSync(.changeSnapshot(snapshot.name), on: instance) {
            try self.verbs().setSnapshotNotes(
                .id(instance.id), snapshot: snapshot.id, notes: notes)
        }
    }

    // MARK: - Delete

    /// Opens the delete-VM sheet.
    ///
    /// `permanently` selects the destructive variant: `false` (the default) moves
    /// the bundle and the chosen externals to Trash, `true` deletes them
    /// immediately, bypassing it.
    package func requestDelete(_ instance: VMInstance, permanently: Bool = false) {
        presenter?.presentDeleteSheet(for: instance, permanently: permanently)
    }

    /// Deletes the VM bundle and the chosen external files, either to the
    /// Trash or immediately (bypassing it).
    package func delete(
        _ instance: VMInstance, deletingExternalIDs: Set<UUID> = [], permanently: Bool = false
    ) async {
        do {
            try await verbs().delete(
                .id(instance.id), permanently: permanently, alsoRemoving: deletingExternalIDs,
                consent: Consent([.deleteVM]))
        } catch let error as CommandError {
            // A second sheet for a VM the first already removed, or one whose
            // state moved while the sheet was up: refused rather than run, and
            // there is nothing to tell the user about a delete they can retry.
            switch error {
            case .notFound, .invalidState, .busy:
                Self.logger.log(
                    .notice,
                    "Refusing delete of '\(instance.name, privacy: .public)': \(error.message(in: .log), privacy: .public)"
                )
            default:
                present(error, failing: .delete(instance.name, permanently: permanently), about: .vm(instance))
            }
        } catch {
            present(error, failing: .delete(instance.name, permanently: permanently), about: .vm(instance))
        }
    }

    // MARK: - Import

    /// Filters `urls` to `.kernova` bundles and imports them, unwaited, into
    /// the folder `folder` identifies, if any, each read and copy holding
    /// `access`, a drop's grants of `urls`, until it has read its bundle
    /// (``VMCommandCore/beginImports(from:intoFolder:holding:)``), which
    /// presents each failure itself.
    ///
    /// Returns, without waiting on any bundle, whether any was handed to an
    /// import — `true` means at least one import was started, not that every
    /// one will succeed.
    @discardableResult
    package func importVMs(
        fromDroppedURLs urls: [URL], intoFolder folder: UUID? = nil, holding access: PasteboardFileAccess? = nil
    ) -> Bool {
        let bundles = urls.filter { VMStorageService.isBundleURL($0) }
        guard !bundles.isEmpty else { return false }
        Self.logger.log(.notice, "Importing \(bundles.count, privacy: .public) bundle(s)")
        verbs().beginImports(from: bundles, intoFolder: folder, holding: access)
        return true
    }

    // MARK: - Show in Finder

    /// Selects the VM's bundle in the Finder.
    package func showVMInFinder(_ instance: VMInstance) {
        runSync(.showInFinder(instance), on: instance) { try self.verbs().showInFinder(.id(instance.id)) }
    }

    // MARK: - Clone

    /// The alternate Clone menu item: clones `instance` as the outcome the
    /// primary item does not make (``AppPreferences/cloneMenuItems(for:)``),
    /// and does nothing where only one is offered.
    package func cloneVMAsAlternate(_ instance: VMInstance) {
        guard let alternate = preferences.cloneMenuItems(for: instance.configuration).alternate
        else { return }
        cloneVM(instance, as: alternate.outcome)
    }

    /// Clones `instance` as `outcome`; `nil` follows the clone preference.
    package func cloneVM(_ instance: VMInstance, as outcome: CloneOutcome? = nil) {
        do {
            try verbs().beginClone(.id(instance.id), outcome: outcome)
        } catch let error as CommandError {
            if case .invalidState = error {
                Self.logger.log(
                    .debug,
                    "Clone skipped for '\(instance.name, privacy: .public)': its state does not allow it"
                )
            } else {
                present(error, failing: .clone(instance), about: .vm(instance))
            }
        } catch {
            present(error, failing: .clone(instance), about: .vm(instance))
        }
    }

    // MARK: - Cancel Preparing

    /// Opens the cancel-create/clone/import confirmation.
    package func requestCancelPreparing(_ arrival: VMArrival) {
        presenter?.presentCancelPreparing(for: arrival)
    }

    /// Cancels an in-flight create, clone or import from that confirmation's confirm.
    package func cancelArrival(_ arrival: VMArrival) {
        do {
            try verbs().cancelPreparing(.id(arrival.id), consent: Consent([.cancelPreparing]))
        } catch let error as CommandError {
            // The arrival settled while the confirmation was up: a failed one
            // left no row, and an adopted one is a VM the cancel refuses.
            Self.logger.log(
                .notice,
                "Nothing to cancel for '\(arrival.name, privacy: .public)': \(error.message(in: .log), privacy: .public)"
            )
        } catch {
            present(error, failing: .cancelArrival(arrival), about: .library)
        }
    }

    // MARK: - Rename

    package enum RenameTarget: Equatable {
        case sidebar(SidebarRename)
        case detail(UUID)
    }

    /// One of the two inline-rename surfaces, without the instance baked in.
    ///
    /// Commit/cancel call sites pass the surface and the instance separately so an
    /// instance/target id mismatch is unrepresentable.
    package enum RenameSurface {
        case sidebar
        case detail

        fileprivate func target(for instance: VMInstance) -> RenameTarget {
            switch self {
            case .sidebar: .sidebar(.entry(instance.id))
            case .detail: .detail(instance.id)
            }
        }
    }

    /// Opens a rename of `instance` in its sidebar row, revealing the row
    /// first (``VMLibrary/selectRevealing(_:in:)``); a VM no row can list is
    /// asked for no rename.
    package func renameVMInSidebar(_ instance: VMInstance) {
        guard library.selectRevealing(instance.id) != nil else {
            Self.logger.log(.notice, "No sidebar row lists '\(instance.name, privacy: .public)' — no rename opened")
            return
        }
        Self.logger.log(.debug, "Starting sidebar rename for '\(instance.name, privacy: .public)'")
        activeRename = .sidebar(.entry(instance.id))
    }

    /// Opens a rename of the `kind` `id` identifies on its section's header;
    /// one the library doesn't list is asked for no rename.
    package func renameGroupInSidebar(_ kind: VMGroupKind, _ id: UUID) {
        guard library.organization.name(of: kind, withID: id) != nil else {
            Self.logger.log(
                .notice, "No \(kind.rawValue, privacy: .public) \(id.uuidString, privacy: .public) — no rename opened")
            return
        }
        activeRename = .sidebar(.group(kind, id))
    }

    /// Commits `name`, typed on the header of the `kind` `id` identifies,
    /// ending that rename while it is still the one open — as
    /// ``commitRename(for:newName:from:)`` ends a VM's.
    ///
    /// An empty or unchanged name, or a group deleted under the edit, changes
    /// nothing, as an empty or unchanged VM name does. Throws what the
    /// library refuses the name with.
    package func commitGroupRename(_ kind: VMGroupKind, _ id: UUID, to name: String) throws {
        clearRename(ifOwnedBy: .sidebar(.group(kind, id)))
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let current = library.organization.name(of: kind, withID: id), !trimmed.isEmpty, trimmed != current
        else { return }
        switch kind {
        case .smartGroup: try library.renameSmartGroup(id, to: trimmed)
        case .folder: try library.renameFolder(id, to: trimmed)
        }
    }

    /// Cancels the rename open on the header of the `kind` `id` identifies,
    /// leaving any rename that has since replaced it.
    package func cancelGroupRename(_ kind: VMGroupKind, _ id: UUID) {
        clearRename(ifOwnedBy: .sidebar(.group(kind, id)))
    }

    package func renameVMInDetail(_ instance: VMInstance) {
        Self.logger.log(.debug, "Starting detail rename for '\(instance.name, privacy: .public)'")
        activeRename = .detail(instance.id)
    }

    /// Commits the rename text from one of the two rename surfaces; an empty or
    /// unchanged name renames nothing, since a field commits on end-editing
    /// whether or not the text changed. Throws what the rename was refused
    /// with, for the surface to show beside its field
    /// (``renaming(_:on:_:)``).
    ///
    /// The marker is only cleared while it still belongs to `surface`'s rename of
    /// `instance`: a commit can fire from a field editor resigning *because* a rename
    /// just started on the other surface (its `makeFirstResponder` synchronously ends
    /// the pending session), and clearing unconditionally would wipe the newer
    /// rename's marker before its UI ever opened.
    package func commitRename(for instance: VMInstance, newName: String, from surface: RenameSurface) throws {
        defer { clearRename(ifOwnedBy: surface.target(for: instance)) }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != instance.name else { return }
        try renaming(on: instance) { try verbs().rename(.id(instance.id), to: trimmed) }
    }

    /// Runs `rename`, a rename on `instance`'s configuration typed in place,
    /// throwing what it was refused with — but logging an operation failure:
    /// a settings write the configuration funnel has already told the user
    /// failed, or a rename naming an item no longer listed, its field
    /// committed after its row went. The verb throws so a wire client hears
    /// about it, and a second alert is not what the user needs.
    private func renaming(on instance: VMInstance, _ rename: () throws -> Void) throws {
        do {
            try rename()
        } catch let error as CommandError where error.isOperationFailure {
            Self.logger.log(
                .notice,
                "A rename on '\(instance.name, privacy: .public)' did not apply: \(error.message(in: .log), privacy: .public)"
            )
        }
    }

    /// Cancels the rename that `surface` has open on `instance`, leaving a rename
    /// that has since moved to the other surface untouched.
    package func cancelRename(for instance: VMInstance, from surface: RenameSurface) {
        clearRename(ifOwnedBy: surface.target(for: instance))
    }

    private func clearRename(ifOwnedBy target: RenameTarget) {
        if activeRename == target {
            activeRename = nil
        }
    }

    // MARK: - Clipboard Policy

    /// Carries an app-wide clipboard paste-ceiling change to every running VM.
    ///
    /// The ceiling lives in `AppPreferences`, so it produces no `VMConfiguration`
    /// diff for `applyLivePolicy` to carry. Two things need it: the guest, which
    /// enforces host→guest pastes against its own copy, and the host's write of
    /// a guest offer the old ceiling cut. Instances with neither no-op.
    package func applyClipboardPasteLimitChange() {
        for instance in instances {
            instance.resendAgentPolicy()
            instance.clipboardPasteCeilingChanged()
        }
    }

    // MARK: - Guest Agent Installer

    /// Performs the action `GuestAgentDiskControl.model(for:in:)` resolves for
    /// `instance` now — the one executor every surface showing that control
    /// calls.
    ///
    /// Ejecting removes the bundled installer from `removableMedia`, and the
    /// reconcile flow performs the runtime detach. An install on a Linux guest
    /// asks what to install first, and attaches nothing until it is answered
    /// (``installLinuxGuestAgent(on:choice:)``). Every other mount attaches the
    /// disk, waiting for the guest's agent on an install and for nothing on a
    /// manage, and shows the next-step alert on every outcome: the alert is the
    /// whole action on two of the verb's three paths — an image already
    /// mounted, and a guest that takes it on virtio for the whole session.
    package func toggleGuestAgentDisk(on instance: VMInstance) async {
        switch GuestAgentDiskControl.model(for: instance, in: capabilities).action {
        case .eject:
            runEdit(.ejectGuestAgentMedia(from: instance), on: instance) {
                try self.verbs().unmountGuestAgentDisk(.id(instance.id))
            }
        case .mount(let purpose):
            let guestOS = instance.configuration.guestOS
            if purpose == .install, guestOS == .linux {
                presenter?.presentLinuxAgentInstallChoice(
                    for: instance, initial: LinuxAgentInstallChoice(seen: instance.seenAgentScopes))
                return
            }
            let awaited = purpose == .install ? guestOS.installedAgentScopes : []
            await runEdit(.attachGuestAgentMedia(to: instance), on: instance) {
                let outcome = try await self.verbs().mountGuestAgentDisk(.id(instance.id), awaiting: awaited)
                self.presenter?.presentInstallerMounted(
                    for: instance, purpose: purpose, delivery: outcome.delivery)
            }
        }
    }

    /// Attaches the Linux agent's disk to `instance`, waiting for the agents
    /// `choice` installs: the answer to the question an install asks. The
    /// question showed the command, so no alert follows.
    package func installLinuxGuestAgent(on instance: VMInstance, choice: LinuxAgentInstallChoice) async {
        await runEdit(.attachGuestAgentMedia(to: instance), on: instance) {
            _ = try await self.verbs().mountGuestAgentDisk(.id(instance.id), awaiting: choice.scopes)
        }
    }

    /// Marks this VM's `.waiting` install nudge as dismissed and persists the choice.
    ///
    /// Every other status the badge shows still surfaces.
    package func dismissAgentInstallNudge(for instance: VMInstance) {
        setAgentInstallNudgeDismissed(true, for: instance)
    }

    /// Sets whether this VM's agent-install nudge is dismissed and persists the
    /// choice, through the `agent.installReminder` key.
    ///
    /// `true` silences the `.waiting` nudge, `false` re-arms it. A surface
    /// showing the flag repaints from the model unless the edit was applied.
    @discardableResult
    package func setAgentInstallNudgeDismissed(_ dismissed: Bool, for instance: VMInstance)
        -> EditOutcome
    {
        setConfiguration(
            [VMConfigurationKeyRegistry.agentInstallReminder.assigning(!dismissed)], on: instance)
    }

    /// Re-arms every reminder the Reminders pane lists, so each shows again
    /// the next time its condition is met: the menu bar quit reminder, the
    /// duplicate machine ID question, the Ephemeral Mode settings notice, and
    /// the agent-install nudge — its app-wide suppression and every VM's
    /// dismissed flag.
    ///
    /// Each VM's flag lives in its own bundle and is persisted individually;
    /// VMs already armed make no edit.
    package func resetAllReminders() {
        menuBarQuitReminderDismissed = false
        duplicateMachineIDQuestionDismissed = false
        ephemeralSettingsBannerDismissed = false
        agentInstallPromptDisabled = false
        let key = VMConfigurationKeyRegistry.agentInstallReminder
        for instance in instances where key.applies(instance.configuration) {
            setAgentInstallNudgeDismissed(false, for: instance)
        }
    }

    // MARK: - Launch Auto-Start

    /// Names of the macOS VMs marked to start automatically, in library order —
    /// which is the order ``startAutomaticVMsForLaunch(_:)`` reaches them in.
    ///
    /// Feeds the Startup section's capacity warning: macOS caps how many macOS
    /// guests run at once, so a longer list than that cap cannot come up whole.
    package var macOSVMNamesMarkedForAutoStart: [String] {
        instances
            .filter {
                $0.configuration.guestOS == .macOS
                    && $0.hostState.startsAutomaticallyOnLaunch
            }
            .map(\.name)
    }

    /// Starts the VMs the launch's library read found marked to start
    /// automatically, `marked` (``VMCommandCore/startVMsMarkedToStartAutomatically(_:)``),
    /// then puts one account of every VM it left undone on screen — held until
    /// a window can show it, on a launch that opens none.
    ///
    /// Nobody is at the machine for this, so it selects and focuses nothing: it
    /// goes through the core rather than the in-app door, and the library is
    /// left showing whatever the user left it on.
    package func startAutomaticVMsForLaunch(_ marked: Set<UUID>) async {
        let results = await commandsLeavingEditsOpen.startVMsMarkedToStartAutomatically(marked)
        guard !results.undone.isEmpty else { return }
        presenter?.presentStartSummary(title: Self.autoStartUndoneTitle, undone: results.undone)
    }

    /// What the launch pass heads its account of the VMs it left undone with.
    static let autoStartUndoneTitle = "Couldn\u{2019}t Start Every VM Set to Start When Kernova Opens"

    // MARK: - Error Handling

    /// Runs one verb taking `action` on `instance`, routing whatever it
    /// refuses with to the right surface.
    private func run(
        _ action: FailedAction, on instance: VMInstance, _ verb: () async throws -> Void
    ) async {
        do {
            try await verb()
        } catch {
            present(error, failing: action, about: .vm(instance))
        }
    }

    /// The synchronous counterpart of ``run(_:on:_:)``.
    private func runSync(_ action: FailedAction, on instance: VMInstance, _ verb: () throws -> Void) {
        do {
            try verb()
        } catch {
            present(error, failing: action, about: .vm(instance))
        }
    }

    /// Runs one edit, routing refusals as ``runSync(_:on:_:)`` does but
    /// logging the failure a race raises instead of alerting on it, and
    /// handing a consent refusal back to the caller that gathers it.
    ///
    /// Two things reach here as
    /// ``CommandError/operationFailed(verb:message:recovery:offering:)``: an edit
    /// naming an attachment the list no longer carries — a note field
    /// committing after its row went, a second alert for a disk the first
    /// already removed — and a settings write the library has already told the
    /// user about. Both were silent before there was a verb to refuse them,
    /// and the verb throws so a wire client hears about it.
    @discardableResult
    private func runEdit(
        _ action: FailedAction, on instance: VMInstance, _ verb: () throws -> Void
    ) -> EditOutcome {
        do {
            try verb()
            return .applied
        } catch {
            return route(error, ofEditOn: instance, failing: action)
        }
    }

    /// The asynchronous counterpart of ``runEdit(_:on:_:)``.
    @discardableResult
    private func runEdit(
        _ action: FailedAction, on instance: VMInstance, _ verb: () async throws -> Void
    ) async -> EditOutcome {
        do {
            try await verb()
            return .applied
        } catch {
            return route(error, ofEditOn: instance, failing: action)
        }
    }

    /// Where ``runEdit(_:on:_:)`` sends what an edit taking `action` threw.
    private func route(
        _ error: any Error, ofEditOn instance: VMInstance, failing action: FailedAction
    ) -> EditOutcome {
        if let command = error as? CommandError {
            if let prompt = command.confirmationPrompt { return .consentRequired(prompt) }
            if command.isOperationFailure {
                Self.logger.log(
                    .debug,
                    "Edit on '\(instance.name, privacy: .public)' did not apply: \(command.message(in: .log), privacy: .public)"
                )
                return .refused
            }
        }
        present(error, failing: action, about: .vm(instance))
        return .refused
    }

    /// Shows a refusal of `action` nobody is waiting for.
    ///
    /// A `kernova:` link has no caller to answer to, so the app is where its
    /// refusal lands — through the same routing every in-app refusal takes, so
    /// a refusal raised before any window can show it waits for one.
    package func surfaceUnawaitedFailure(_ failure: CommandError, failing action: FailedAction) {
        present(failure, failing: action, about: .library)
    }

    /// The single place an error about `subject`, which `action` ended with,
    /// becomes something on screen.
    ///
    /// A consent refusal opens the sheet that gathers it; a failure carrying a
    /// recovery opens the alert that offers it; a shutdown the guest didn't
    /// carry out is about the session it was asked of, and offers the force
    /// stop its message names; everything else is an error alert offering
    /// the steps its message names (``steps(offeredBy:)``). Each is headed as
    /// ``FailedAction/heading(reporting:)`` heads it.
    func present(_ error: any Error, failing action: FailedAction, about subject: AlertSubject) {
        let title = action.heading(reporting: error)
        guard let command = error as? CommandError else {
            surfaceError(error.localizedDescription, title: title, about: subject)
            return
        }
        switch (command, subject) {
        case (.confirmationRequired(let prompt), .vm(let instance)):
            presentConfirmation(prompt, titled: title, for: instance)
        case (.confirmationRequired(let prompt), .library):
            Self.logger.log(
                .debug,
                "No sheet to raise for an unconsented \(prompt.kind.rawValue, privacy: .public) about no VM"
            )
        case (.operationFailed(_, _, .removeStartFailedAttachment(let failure)?, _), .vm(let instance)):
            presenter?.presentStartFailedAttachment(failure, title: title, for: instance)
        case (.operationFailed(.start, let message, _, let steps), .vm(let instance)):
            presenter?.presentStartFailure(message, title: title, offering: steps, for: instance)
        case (.shutdownNotCarriedOut(let failure), .vm(let instance)):
            presenter?.presentError(
                command.message(in: .app), title: title, about: .session(instance, failure.session),
                offering: failure.offersForceStop ? [.forceStop(instance)] : [])
        case (.operationFailed(_, let message, _, let steps), _):
            presenter?.presentError(message, title: title, about: subject, offering: steps)
        default:
            presenter?.presentError(
                command.message(in: .app), title: title, about: subject, offering: steps(offeredBy: command))
        }
    }

    /// The steps `command`'s message names that the app can take: those it
    /// carries, and a conflict's, read from the VM and setting it names — a
    /// Stop only of a VM the library still lists.
    private func steps(offeredBy command: CommandError) -> [ErrorAlertStep] {
        guard case .conflict(_, let other, _) = command else { return command.offeredSteps }
        return command.dto.conflictSteps.compactMap { step in
            switch step {
            case .stopOther: instances.first { $0.id == other.id }.map(ErrorAlertStep.stop)
            case .offerToStartAnyway: .openSettings(.pane(.advanced))
            }
        }
    }

    /// Opens the sheet that gathers the consent a refusal is asking for.
    ///
    /// A Stop the user asked for that only the core can tell is destructive
    /// opens one: a suspended VM whose stop discards its saved state. A start
    /// beside a VM sharing its machine identity arrives here only when it
    /// could not be asked (``runAsking(_:on:then:_:)``), and is shown, headed
    /// `title`, as the refusal it stands for. Every other confirmation is
    /// raised by the `request…` method that opens its own sheet and knows the
    /// arguments — which VM, which snapshot, Trash or immediate — that the
    /// prompt alone does not carry.
    private func presentConfirmation(
        _ prompt: ConfirmationPrompt, titled title: String, for instance: VMInstance
    ) {
        switch prompt.kind {
        case .forceStop:
            presenter?.presentForceStop(for: instance)
        case .cancelRestart:
            presenter?.presentCancelRestart(prompt, for: instance)
        case .startBesideSharedMachineIdentity:
            // Raised where it could not be asked: the refusal it stands for.
            surfaceError(prompt.message, title: title, about: .vm(instance))
        default:
            Self.logger.log(
                .debug,
                "No sheet to raise for an unconsented \(prompt.kind.rawValue, privacy: .public)"
            )
        }
    }

    /// Routes an error message composed upstream, headed `title`, to the
    /// presenter; an `Error` goes through ``present(_:failing:about:)``
    /// instead.
    func surfaceError(_ message: String, title: String, about subject: AlertSubject) {
        presenter?.presentError(message, title: title, about: subject, offering: [])
    }
}
