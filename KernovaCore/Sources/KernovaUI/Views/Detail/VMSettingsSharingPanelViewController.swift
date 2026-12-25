import AppKit
import KernovaCommandModel
import KernovaCore

/// The Sharing category: shared directories, the guest-agent settings the
/// guest's agent offers, and the USB accessories this VM takes back on its
/// own.
@MainActor
final class VMSettingsSharingPanelViewController: NSViewController, VMSettingsPanel {
    let context: VMSettingsPanelContext
    let category = VMSettingsCategory.sharing
    private var lockRegistry = VMSettingsLockRegistry()
    /// The Shared Directories lock, held apart from ``lockRegistry``: a running
    /// guest whose shares ride one device still takes some share edits, so this
    /// section locks on its own offers rather than on the pane's read-only state.
    private var sharesLockRegistry = VMSettingsLockRegistry()

    private let panelStack = NSStackView()

    private var currentSharedDirectories: NamedList<SharedDirectory> {
        instance.configuration.sharedDirectories ?? []
    }

    private static let guestAgentTitle = "Guest Agent"
    private static let usbPairingsTitle = "Remembered USB Accessories"

    /// Every Guest Agent row lives in host state and the remembered accessories
    /// in `usb-accessories.json`, neither of which a snapshot holds.
    var keptThroughEphemeralRevert: [String] {
        var kept = [Self.guestAgentTitle]
        if case .success(let pairings) = pairingsRead, !pairings.isEmpty { kept.append(Self.usbPairingsTitle) }
        return kept
    }

    init(context: VMSettingsPanelContext) {
        self.context = context
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("VMSettingsSharingPanelViewController does not support NSCoder")
    }

    override func loadView() {
        panelStack.orientation = .vertical
        panelStack.alignment = .leading
        panelStack.spacing = Spacing.section
        panelStack.translatesAutoresizingMaskIntoConstraints = false
        view = panelStack
    }

    // MARK: - Panel

    func rebuild() {
        loadViewIfNeeded()
        panelStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        lockRegistry.removeAll()
        sharesLockRegistry.removeAll()

        for section in [buildSharedDirectoriesSection(), buildGuestAgentSection(), buildUSBPairingsSection()] {
            addGroupedFormFullWidth(section, to: panelStack)
        }
        armPairingLoop()
    }

    /// ``prepareForDisappearance()`` cancels the observation loop, so
    /// re-appearing starts a fresh one.
    func hostDidAppear() {
        armPairingLoop()
    }

    func refresh() {
        lockRegistry.apply(isReadOnly: isReadOnly)
        sharesLockRegistry.apply(isReadOnly: !shownShareOffers.contains(where: \.isOffered))
        refreshGuestAgent()
        refreshSharedList()
        refreshUSBPairings()
    }

    func prepareForDisappearance() {
        pairingLoop?.cancel()
        pairingLoop = nil
    }

    /// What `edit` of this VM's shared-directory list is offered as.
    private func sharesOffer(
        _ edit: SharedDirectoryListEdit
    ) -> VMCapabilityCatalog.SharedDirectoriesOffer {
        viewModel.capabilities.sharedDirectoriesOffer(edit, on: instance)
    }

    /// The rule a running VM holds its first share's add and its last share's
    /// removal to.
    static let sharingDeviceCaption = StoppedVMChange.firstOrLastSharedDirectory.sentence

    // Shared Directories
    private var sharedListStack = NSStackView()
    private var addSharedButton = NSButton()
    /// States ``sharingDeviceCaption`` while a control it disables is shown.
    private var sharingDeviceCaptionView: GroupedFormStateNote?
    /// The shared-directory rows and the diff behind them, rebuilt with the
    /// section's list stack.
    private var sharedList: VMSettingsKeyedListController<VMSettingsRenderedRow, AttachmentRowView>?

    // Guest Agent
    private var logForwardingSwitch = NSSwitch()
    private var installReminderSwitch = NSSwitch()
    /// Explains the disabled install-reminder row while the prompt is off
    /// app-wide.
    private var installReminderOverrideCaption: GroupedFormStateNote?
    private var dropFilesSwitch = NSSwitch()
    private var clipboardSwitch = NSSwitch()
    private var clipboardPassthroughSwitch = NSSwitch()
    /// Why the guest takes no files copied on this Mac, while its agent says so.
    private var clipboardFilesNote: GroupedFormStateNote?

    // Remembered USB accessories
    private var pairingListStack = NSStackView()
    /// States the refusal the section's read last answered with.
    private var pairingRefusalNote: GroupedFormStateNote?
    private var pairingRefusal: String?
    /// The whole section, hidden while it has nothing to say.
    private var pairingSection = NSView()
    private var pairingLoop: ObservationLoop?

    /// This VM's remembered accessories as the command core reads them for
    /// `kernova usb rules` and Shortcuts, or the refusal it answers with — so
    /// the section lists what every door lists, and a process that can't pass
    /// accessories through lists none.
    private var pairingsRead: Result<[USBPairingSummary], any Error> {
        Result { try viewModel.commandsLeavingEditsOpen.usbPairings(of: .id(instance.id)) }
    }

    // MARK: Shared Directories

    private func buildSharedDirectoriesSection() -> NSView {
        sharedListStack = makeGroupedFormListStack()
        sharedList = VMSettingsKeyedListController(
            listStack: sharedListStack, emptyMessage: "No shared directories")
        addSharedButton = makeGroupedFormPushButton(
            "Add Shared Directory…", target: self, action: #selector(addSharedTapped))
        let card = makeGroupedFormCard(rows: [
            sharedListStack, makeGroupedFormButtonRow([addSharedButton]),
        ])
        let caption = GroupedFormStateNote(
            Self.sharingDeviceCaption,
            shownWhen: { [weak self] in self?.showsSharingDeviceRule ?? false })
        sharingDeviceCaptionView = caption

        // Read on each click: the guest's macOS version, which decides the
        // resume note, arrives with the agent after the panel is built.
        let header = sharesLockRegistry.makeHeader("Shared Directories", editableWhen: .stopped) { [weak self] in
            guard let self else { return [] }
            return Self.sharedDirectoriesInfoParagraphs(for: self.instance.effectiveConfiguration)
        }
        return makeGroupedFormSection([header, card, caption])
    }

    /// The Shared Directories header's info for `configuration`'s guest.
    static func sharedDirectoriesInfoParagraphs(
        for configuration: VMConfiguration
    ) -> [InfoPopoverParagraph] {
        let virtioFSLimits = InfoPopoverParagraph.body(
            "VirtioFS has known framework limitations — files may intermittently appear missing, and host/guest permission mapping can differ."
        )
        guard configuration.guestOS == .macOS else {
            return [
                .body(
                    "Exposed as virtiofs mounts. Each share gets a numbered tag (`share0`, `share1`, …) in list order. Mount with:"
                ),
                .code("mount -t virtiofs share0 /mnt/myshare"),
                virtioFSLimits,
            ]
        }
        var paragraphs: [InfoPopoverParagraph] = [
            .body("Auto-mounts at `/Volumes/My Shared Files/` in the guest."),
            virtioFSLimits,
        ]
        if configuration.sharedDirectoriesBreakOnResume {
            paragraphs.append(
                .body(
                    "On macOS 13, a shared directory can become unreadable in the guest after the virtual machine resumes from Suspend. Restarting the guest makes it readable again."
                ))
        }
        return paragraphs
    }

    // MARK: Remembered USB Accessories

    /// The accessories this VM takes back on its own, each with the button that
    /// forgets it — or, where the read of them refuses, its refusal, which in
    /// a process that can't pass accessories through names what it needs.
    ///
    /// Here rather than in the Virtual Machine menu because the rows that most
    /// need removing name hardware that is in a drawer, and a menu can only
    /// list what is plugged in. Here rather than Storage because a passthrough
    /// accessory is not part of the VM's configuration, while Sharing is
    /// already what the host hands this guest while it runs.
    private func buildUSBPairingsSection() -> NSView {
        pairingListStack = makeGroupedFormListStack()
        let refusalNote = GroupedFormStateNote { [weak self] in self?.pairingRefusal }
        pairingRefusalNote = refusalNote
        // Not lockable: a remembered accessory is a preference about what to
        // attach, which the pane's read-only state pins none of.
        let section = makeGroupedFormSection([
            lockRegistry.makeHeader(
                Self.usbPairingsTitle,
                paragraphs: [
                    .body(
                        "Passing a USB accessory through to this virtual machine remembers it. Kernova hands it back whenever both the accessory and this virtual machine are available — when you plug it in, and when the virtual machine starts."
                    ),
                    .body(
                        "Taking an accessory back from the USB Device menu forgets it, as does removing it here."
                    ),
                ]),
            makeGroupedFormCard(rows: [pairingListStack], notes: [refusalNote]),
        ])
        pairingSection = section
        return section
    }

    private func refreshUSBPairings() {
        let read = pairingsRead
        let pairings = (try? read.get()) ?? []
        let forgets = viewModel.capabilities.isAvailable(.forgetUSBPairing, on: instance)
        clearGroupedFormStack(pairingListStack)
        for pairing in pairings {
            let row = USBAccessoryPairingRowView(
                pairing: pairing, isEnabled: forgets, target: self, action: #selector(forgetPairingTapped))
            addGroupedFormFullWidth(row, to: pairingListStack)
        }
        pairingListStack.isHidden = pairings.isEmpty
        if case .failure(let refusal) = read {
            pairingRefusal = refusal.localizedDescription
        } else {
            pairingRefusal = nil
        }
        pairingRefusalNote?.refresh()
        // Absent rather than an empty list: a VM that has never been handed an
        // accessory, where the read answers, has nothing to say about them.
        pairingSection.isHidden = pairings.isEmpty && pairingRefusal == nil
    }

    /// Re-renders the list whenever the set changes, so an accessory placed or
    /// taken back while this panel is open lands without a revisit.
    private func armPairingLoop() {
        pairingLoop?.cancel()
        pairingLoop = observeRecurring(
            track: { [instance] in _ = instance.usbPairings },
            apply: { [weak self] in self?.refreshUSBPairings() })
    }

    @objc private func forgetPairingTapped(_ sender: NSButton) {
        guard let key = sender.identifier?.rawValue else { return }
        viewModel.forgetUSBAccessory(key: key, on: instance)
    }

    // MARK: Guest Agent

    /// The Guest Agent header's info for `guestOS`: the prerequisite every row
    /// in the section shares.
    static func agentDependencyInfo(for guestOS: VMGuestOS) -> [InfoPopoverParagraph] {
        switch guestOS {
        case .macOS:
            [
                .body(
                    "Clipboard sharing, drag and drop, and log forwarding need the Kernova guest agent in the guest. Kernova offers to install or update it from the Virtual Machine menu."
                )
            ]
        case .linux:
            [
                .body(
                    "Clipboard sharing and drag and drop need the Kernova session agent installed for the user logged in to the desktop at the guest's screen; the system service alone doesn't share the clipboard or handle drag and drop. Log forwarding needs either one. Kernova offers to install or update them from the Virtual Machine menu."
                )
            ]
        }
    }

    /// The "Clipboard sharing" row's info for `guestOS`.
    static func clipboardSharingInfo(for guestOS: VMGuestOS) -> [InfoPopoverParagraph] {
        switch guestOS {
        case .macOS:
            [.body("Shares the clipboard between this Mac and the guest.")]
        case .linux:
            [
                .body("Shares text, images and files between this Mac and the guest."),
                .body(
                    "The guest pastes files copied on this Mac from a folder the guest agent mounts with FUSE, which needs the guest\u{2019}s fuse3 package. A file is sent from this Mac as the guest reads it, and a folder is sent whole when the guest first opens it. A file whose size changes on this Mac after it\u{2019}s copied doesn\u{2019}t paste until it\u{2019}s copied again. As with a copy in Files, the guest is offered the files and their paths, so an image file pastes as a file, not as its picture."
                ),
                .body(
                    "Needs a GNOME desktop, and the session agent installed for the user logged in to it at the guest's screen."
                ),
                .body(
                    "In a Wayland session, sharing starts the guest's X11 compatibility server, Xwayland, if it isn't already running, and it keeps running until that user logs out, even after sharing is turned off."
                ),
            ]
        }
    }

    /// The "Drag and drop files" row's info for `guestOS`.
    static func dropFilesInfo(for guestOS: VMGuestOS) -> [InfoPopoverParagraph] {
        switch guestOS {
        case .macOS:
            [
                .body(
                    "Lets you drag files and folders between this Mac and the virtual machine's display. Files dropped on the display go to the guest's Downloads folder; files dragged out of it are copied where you drop them."
                )
            ]
        case .linux:
            [
                .body(
                    "Lets you drag files and folders between this Mac and the virtual machine's display. Files dropped on the display go to the Downloads folder of the user logged in to the desktop at the guest's screen, or to their home folder if no Downloads folder is set for them; files dragged out of it are copied where you drop them."
                ),
                .body(
                    "Dragging out needs a GNOME desktop and an app running on Wayland, as Files does; a drag from an app running under X11 stays in the virtual machine. A file dragged well past the display's edge can't be dropped back in the virtual machine; start the drag again."
                ),
                .body(
                    "Needs the session agent installed for that user; the system service alone doesn't handle drag and drop."
                ),
                .body(
                    "In a Wayland session, drag and drop starts the guest's X11 compatibility server, Xwayland, if it isn't already running, and it keeps running until that user logs out, even after drag and drop is turned off."
                ),
            ]
        }
    }

    /// The "Forward guest logs" row's info for `guestOS`.
    static func logForwardingInfo(for guestOS: VMGuestOS) -> [InfoPopoverParagraph] {
        switch guestOS {
        case .macOS:
            [
                .body(
                    "Streams `os.Logger` records from the macOS guest agent to this Mac, where they appear in Console.app under `app.kernova.guest`."
                )
            ]
        case .linux:
            [
                .body(
                    "Streams the Linux guest agent's own log records to this Mac, where they appear in Console.app under `app.kernova.guest`. Other records in the guest's journal are not forwarded."
                )
            ]
        }
    }

    /// Shown under the "Show install reminder" row while the app-wide
    /// preference turns the install prompt off, so the greyed row reads as
    /// controlled elsewhere.
    static let installPromptDisabledCaption = "Turned off for all virtual machines in Settings → Reminders."

    /// Info-popover copy for the "Automatic clipboard passthrough" toggle.
    static let passthroughInfoParagraphs: [InfoPopoverParagraph] = [
        .body(
            "Forwards this Mac's clipboard to the guest automatically and writes the guest's clipboard here — one clipboard, with no copy command in either direction. Requires clipboard sharing."
        ),
        .body(
            "Because the guest then continuously reads whatever you copy (including passwords), turning it on asks for confirmation."
        ),
        .body(
            "To offer each file you copy on this Mac to the guest, Kernova reads it, and macOS may ask you to allow Kernova access to where the file is, such as your photo library."
        ),
    ]

    /// The Guest Agent group: a row for each setting the guest agent carries.
    private func buildGuestAgentSection() -> NSView {
        let guestOS = instance.configuration.guestOS
        // Not lockable — every toggle here takes effect live.
        logForwardingSwitch = makeGroupedFormSwitch(target: self, action: #selector(logForwardingToggled))
        clipboardSwitch = makeGroupedFormSwitch(target: self, action: #selector(clipboardToggled))
        clipboardPassthroughSwitch = makeGroupedFormSwitch(target: self, action: #selector(clipboardPassthroughToggled))
        dropFilesSwitch = makeGroupedFormSwitch(target: self, action: #selector(dropFilesToggled))
        installReminderSwitch = makeGroupedFormSwitch(target: self, action: #selector(installReminderToggled))
        let overrideCaption = GroupedFormStateNote(
            Self.installPromptDisabledCaption,
            shownWhen: { [weak self] in self?.viewModel.preferences.agentInstallPromptDisabled ?? false })
        installReminderOverrideCaption = overrideCaption
        let filesNote = GroupedFormStateNote(content: { [weak self] in self?.instance.clipboardFilesAbsence?.reason })
        clipboardFilesNote = filesNote
        let rows: [NSView] = [
            makeGroupedFormCardRow(
                "Forward guest logs", control: logForwardingSwitch, info: Self.logForwardingInfo(for: guestOS)),
            // Passthrough rides on sharing — it goes inert when sharing is off —
            // so it nests as a sub-option rather than an equal sibling toggle.
            makeGroupedFormSubOptionGroup(
                primary: GroupedFormNotedRow(
                    makeGroupedFormCardRow(
                        "Clipboard sharing", control: clipboardSwitch, info: Self.clipboardSharingInfo(for: guestOS)),
                    notes: [filesNote]),
                subOption: makeGroupedFormCardRow(
                    "Automatic clipboard passthrough", control: clipboardPassthroughSwitch,
                    info: Self.passthroughInfoParagraphs)),
            makeGroupedFormCardRow(
                "Drag and drop files", control: dropFilesSwitch, info: Self.dropFilesInfo(for: guestOS)),
            GroupedFormNotedRow(
                makeGroupedFormCardRow(
                    "Show install reminder", control: installReminderSwitch,
                    info: [
                        .body(
                            "Surfaces the install icon in the sidebar while no guest agent has connected. Turn off to suppress the nudge for this VM. The agent\u{2019}s other indicators (Guest agent update available, Guest agent can\u{2019}t update in place, Guest agent disconnected) are not affected."
                        )
                    ]),
                notes: [overrideCaption]),
        ]
        return makeGroupedFormSection([
            lockRegistry.makeHeader(Self.guestAgentTitle, paragraphs: Self.agentDependencyInfo(for: guestOS)),
            makeGroupedFormCard(rows: rows),
        ])
    }

    /// Refreshes the agent rows on screen.
    private func refreshGuestAgent() {
        let forwardsLogs = instance.hostState.agentLogForwardingEnabled
        logForwardingSwitch.state = forwardsLogs ? .on : .off
        applyGroupedFormRowEnabled(
            isAvailable(VMConfigurationKeyRegistry.agentLogForwarding, writing: String(!forwardsLogs)),
            control: logForwardingSwitch)
        let shares = instance.hostState.clipboardSharingEnabled
        clipboardSwitch.state = shares ? .on : .off
        applyGroupedFormRowEnabled(
            isAvailable(VMConfigurationKeyRegistry.clipboardSharing, writing: String(!shares)),
            control: clipboardSwitch)
        let passthroughOn = instance.hostState.clipboardPassthroughEnabled
        clipboardFilesNote?.refresh()
        clipboardPassthroughSwitch.state = passthroughOn ? .on : .off
        applyGroupedFormRowEnabled(
            isAvailable(VMConfigurationKeyRegistry.clipboardPassthrough, writing: String(!passthroughOn)),
            control: clipboardPassthroughSwitch)
        let dropsFiles = instance.hostState.dropFilesEnabled
        dropFilesSwitch.state = dropsFiles ? .on : .off
        applyGroupedFormRowEnabled(
            isAvailable(VMConfigurationKeyRegistry.dropFiles, writing: String(!dropsFiles)),
            control: dropFilesSwitch)
        // The switch shows this VM's own choice, which the key refuses to
        // move while the reminder is off for every VM.
        let reminds = !instance.hostState.agentInstallNudgeDismissed
        installReminderSwitch.state = reminds ? .on : .off
        applyGroupedFormRowEnabled(
            isAvailable(VMConfigurationKeyRegistry.agentInstallReminder, writing: String(!reminds)),
            control: installReminderSwitch)
        installReminderOverrideCaption?.refresh()
    }

    /// The offers of the share controls on screen: Add always, and a Remove or
    /// read-only switch only beside a share.
    private var shownShareOffers: [VMCapabilityCatalog.SharedDirectoriesOffer] {
        let edits: [SharedDirectoryListEdit] =
            currentSharedDirectories.isEmpty ? [.add] : [.add, .change, .remove]
        return edits.map(sharesOffer)
    }

    /// Whether a control the first-or-last-share rule disables is on screen.
    private var showsSharingDeviceRule: Bool {
        shownShareOffers.contains(.changesSharingDevice)
    }

    private func refreshSharedList() {
        let directories = currentSharedDirectories
        let addOffer = sharesOffer(.add)
        let readOnlyOffer = sharesOffer(.change)
        let removeOffer = sharesOffer(.remove)
        applyGroupedFormRowEnabled(addOffer.isOffered, control: addSharedButton)
        let models = directories.map { directory -> VMSettingsRenderedRow in
            let isMissing = !context.fileMonitor.exists(directory.path)
            return VMSettingsRenderedRow(
                id: directory.id,
                iconSystemName: "folder",
                title: directory.name,
                notes: "",
                subtitle: directory.path,
                isMissing: isMissing,
                missingPath: isMissing ? directory.path : nil,
                readOnly: directory.readOnly,
                readAccessOnly: directory.readAccessOnly,
                controlsEnabled: readOnlyOffer.isOffered,
                ejectEnabled: removeOffer.isOffered)
        }
        sharingDeviceCaptionView?.refresh()
        sharedList?.update(
            models,
            makeRow: { model in makeSharedRow(model) },
            applyRow: { model, row in row.update(model) })
    }

    /// Builds one shared-directory row.
    ///
    /// The name is the folder's — which is also what the guest mounts by — and
    /// a share carries no note, so the title line renders without its inline
    /// editor while the read-only switch and the remove button stay live.
    private func makeSharedRow(_ model: VMSettingsRenderedRow) -> AttachmentRowView {
        let icon = AttachmentIconButton()
        icon.configure(systemName: model.iconSystemName, missingPath: model.missingPath)
        let row = AttachmentRowView(
            itemID: model.id,
            title: model.title,
            notes: model.notes,
            controlsEnabled: model.controlsEnabled,
            icon: icon,
            subtitle: makeAttachmentSubtitleLabel(path: model.subtitle, isMissing: model.isMissing),
            readOnly: model.readOnly,
            readAccessOnly: model.readAccessOnly,
            ejectEnabled: model.ejectEnabled,
            isTitleEditable: false)
        row.onReadOnlyToggled = { [weak self] id, readOnly in
            guard let self else { return !readOnly }
            viewModel.setSharedDirectoryReadOnly(id, readOnly: readOnly, on: instance)
            return currentSharedDirectories.first { $0.id == id }?.readOnly ?? false
        }
        row.onEject = { [weak self] id in
            guard let self else { return }
            viewModel.removeSharedDirectory(id, from: instance)
        }
        row.contextMenu = { [weak self] in self?.buildSharedContextMenu(model.id) }
        return row
    }

    /// Builds the right-click menu for a shared-directory row, lazily at click
    /// time so it reflects whether the folder is there now.
    private func buildSharedContextMenu(_ id: UUID) -> NSMenu? {
        guard let directory = currentSharedDirectories.first(where: { $0.id == id }) else {
            return nil
        }
        let menu = NSMenu()
        // Show in Finder's enablement is managed here, from file presence, so
        // opt out of auto-validation.
        menu.autoenablesItems = false
        let showInFinder = sharedMenuItem(
            "Show in Finder", #selector(menuSharedShowInFinder(_:)), id)
        // Nothing to reveal when the folder is gone.
        showInFinder.isEnabled = context.fileMonitor.exists(directory.path)
        menu.addItem(showInFinder)
        menu.addItem(sharedMenuItem("Copy Path", #selector(menuSharedCopyPath(_:)), id))
        menu.addItem(sharedMenuItem("Copy File Name", #selector(menuSharedCopyFileName(_:)), id))
        return menu
    }

    private func sharedMenuItem(_ title: String, _ action: Selector, _ id: UUID) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = id.uuidString
        return item
    }

    /// The folder a shared-directory menu item stands for, read fresh so an
    /// edit landing since the menu was built is reflected.
    private func sharedDirectoryURL(from sender: NSMenuItem) -> URL? {
        guard let raw = sender.representedObject as? String, let id = UUID(uuidString: raw),
            let directory = currentSharedDirectories.first(where: { $0.id == id })
        else { return nil }
        return URL(fileURLWithPath: directory.path)
    }

    @objc private func menuSharedShowInFinder(_ sender: NSMenuItem) {
        guard let url = sharedDirectoryURL(from: sender) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func menuSharedCopyPath(_ sender: NSMenuItem) {
        guard let url = sharedDirectoryURL(from: sender) else { return }
        copyToPasteboard(url.path(percentEncoded: false))
    }

    @objc private func menuSharedCopyFileName(_ sender: NSMenuItem) {
        guard let url = sharedDirectoryURL(from: sender) else { return }
        copyToPasteboard(url.lastPathComponent)
    }

    @objc private func logForwardingToggled() {
        write(
            VMConfigurationKeyRegistry.agentLogForwarding.assigning(
                logForwardingSwitch.state == .on))
    }

    @objc private func installReminderToggled() {
        write(
            VMConfigurationKeyRegistry.agentInstallReminder.assigning(
                installReminderSwitch.state == .on))
    }

    // MARK: Shared

    @objc private func addSharedTapped() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = "Select directories to share with the VM"
        panel.prompt = "Share"
        guard let window = view.window else { return }
        let instance = instance
        panel.beginSheet(on: window) { [viewModel] response in
            guard response == .OK else { return }
            viewModel.addSharedDirectories(panel.urls.map(PickedFile.init(picking:)), to: instance)
        }
    }

    // MARK: - Mirrored toggles

    // Each hands the intended value to the shell, which owns the one write path
    // every surface showing the setting shares.

    @objc private func clipboardToggled() {
        setToggle(.clipboardSharing, to: clipboardSwitch.state == .on)
    }

    @objc private func dropFilesToggled() {
        setToggle(.dropFiles, to: dropFilesSwitch.state == .on)
    }

    @objc private func clipboardPassthroughToggled() {
        setToggle(.clipboardPassthrough, to: clipboardPassthroughSwitch.state == .on)
    }
}
