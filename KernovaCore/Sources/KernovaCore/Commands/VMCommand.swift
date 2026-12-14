import Foundation

/// Every command the app offers a person on a VM, declared once: what each
/// is called on each surface, and the ``VMCapability`` that gates it.
///
/// A case cannot exist without an answer from ``presentation(on:surface:capabilities:preferences:)``
/// on every surface, since its switches are exhaustive. KernovaUI builds every
/// menu, toolbar and button from these answers and performs the command in one
/// owner, so a command is named, gated and performed the same wherever it is
/// shown.
package enum VMCommand: Equatable {
    /// Start, with the install and download flavors a pending setup gives it.
    case start
    case startInRecovery
    /// The one play control of a toolbar: Resume where the VM takes it, and
    /// Start otherwise.
    case startOrResume
    case pause
    case resume
    case stop
    case restart
    case cancelRestart
    case stopAnyway
    case restartAnyway
    case forceStop
    case forceRestart
    case suspend
    case takeSnapshot
    case togglePopOut
    case toggleFullscreen
    case showDisplayWindow
    case toggleSettingsPane
    case rename
    case clone
    /// Clone with the machine-ID outcome ``clone`` does not make.
    case cloneAlternate
    case showInFinder
    case moveToTrash
    case deleteImmediately
    case copyGuestClipboardToMac
    case copyMacClipboardToGuest
    case toggleClipboardPassthrough
    case showGuestAgentStatus
    case toggleGuestAgentDisk
    /// One entry of the Revert to Snapshot list.
    case revertToSnapshot(VMSnapshot)
    /// One entry of the USB Device list that attaches an accessory the guest does not hold.
    case attachUSBAccessory(registryID: UInt64, name: String)
    /// One entry of the USB Device list that detaches an accessory the guest holds.
    case detachUSBAccessory(registryID: UInt64, deviceID: UUID, name: String)
}

/// Where a command is shown, which decides its wording and, for the display
/// commands, its gate.
package enum VMCommandSurface: Equatable {
    /// The menu bar, the sidebar's context menu, the submenus and the status
    /// item: they share every title and gate.
    case menu
    case libraryToolbar
    case displayWindowToolbar
    /// The buttons the library's display pane shows while the display is
    /// elsewhere.
    case displayPlaceholder
}

/// How one command presents on one surface for one VM.
package struct VMCommandPresentation: Equatable {
    /// The menu title, or the toolbar label.
    package var title: String
    /// The line a menu item shows beneath its title, saying why it is
    /// unavailable.
    package var subtitle: String?
    package var toolTip: String?
    /// The SF Symbol name of a toolbar item.
    package var symbol: String?
    /// The name a fresh toolbar item takes in the customization palette.
    package var paletteLabel: String
    /// Whether the command can be invoked now.
    package var isEnabled: Bool
    /// Whether the VM's own state offers the command at all — what a surface
    /// that hides an unavailable command reads.
    package var isApplicable: Bool
    package var isHidden: Bool
    /// Whether the command's checkmark shows, for the commands that carry one.
    package var isOn: Bool?

    package init(
        title: String, subtitle: String? = nil, toolTip: String? = nil, symbol: String? = nil,
        paletteLabel: String? = nil, isEnabled: Bool, isApplicable: Bool, isHidden: Bool = false,
        isOn: Bool? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.toolTip = toolTip
        self.symbol = symbol
        self.paletteLabel = paletteLabel ?? title
        self.isEnabled = isEnabled
        self.isApplicable = isApplicable
        self.isHidden = isHidden
        self.isOn = isOn
    }
}

extension VMLibraryViewModel {
    /// How `command` presents on `surface` for `instance`, or `nil` where the
    /// surface does not offer it.
    package func presentation(
        of command: VMCommand, on instance: VMInstance?, surface: VMCommandSurface
    ) -> VMCommandPresentation? {
        command.presentation(on: instance, surface: surface, capabilities: capabilities, preferences: preferences)
    }
}

extension VMCommand {
    /// How this command presents on `surface` for `instance`, or `nil` where
    /// the surface does not offer it.
    ///
    /// With no VM the answer is the command's default wording, disabled and not
    /// applicable.
    @MainActor
    package func presentation(
        on instance: VMInstance?, surface: VMCommandSurface, capabilities: VMCapabilityCatalog,
        preferences: AppPreferences
    ) -> VMCommandPresentation? {
        let reading = Reading(instance: instance, capabilities: capabilities, preferences: preferences)
        switch surface {
        case .menu:
            return menuPresentation(reading)
        case .libraryToolbar, .displayWindowToolbar, .displayPlaceholder:
            return controlPresentation(reading, surface: surface)
        }
    }
}

// MARK: - Reading

/// What one presentation reads: the VM, and the predicates and preferences its
/// answers come from.
@MainActor
private struct Reading {
    let instance: VMInstance?
    let capabilities: VMCapabilityCatalog
    let preferences: AppPreferences

    var hasVM: Bool { instance != nil }

    func isAvailable(_ capability: VMCapability) -> Bool {
        instance.map { capabilities.isAvailable(capability, on: $0) } ?? false
    }

    func isApplicable(_ capability: VMCapability) -> Bool {
        instance.map { capabilities.isApplicable(capability, to: $0) } ?? false
    }

    /// A command enabled where `capability` is available and offered where it
    /// is applicable.
    func gated(
        _ title: String, _ capability: VMCapability, symbol: String? = nil, toolTip: String? = nil,
        paletteLabel: String? = nil
    ) -> VMCommandPresentation {
        VMCommandPresentation(
            title: title, toolTip: toolTip, symbol: symbol, paletteLabel: paletteLabel,
            isEnabled: isAvailable(capability), isApplicable: isApplicable(capability))
    }

    /// Whether a display command can be invoked from `surface`: a display
    /// window and the placeholder standing in for one are the display itself,
    /// so their commands stay live through the transitional states that make an
    /// external display unusable from the library window, which every other
    /// surface reads the capability for.
    func displayCommandIsAvailable(_ capability: VMCapability, on surface: VMCommandSurface) -> Bool {
        guard hasVM else { return false }
        switch surface {
        case .displayWindowToolbar, .displayPlaceholder: return true
        case .libraryToolbar, .menu: return isAvailable(capability)
        }
    }
}

// MARK: - Menu

extension VMCommand {
    @MainActor
    fileprivate func menuPresentation(_ r: Reading) -> VMCommandPresentation? {
        switch self {
        case .start:
            return r.gated(r.instance?.startAction.label ?? AppCommandTitle.start, .start)
        case .startInRecovery:
            return r.gated("Start in Recovery Mode\u{2026}", .startInRecovery)
        case .pause:
            return r.gated(AppCommandTitle.pause, .pause)
        case .resume:
            return r.gated(AppCommandTitle.resume, .resume)
        case .restart:
            return r.gated(AppCommandTitle.restart, .restart)
        case .suspend:
            return r.gated(AppCommandTitle.suspend, .suspend)
        case .stop:
            // The slot stands for the stop and the discard of a suspended VM's saved state.
            let action = r.instance.map { r.capabilities.stopAction(for: $0) }
            return VMCommandPresentation(
                title: action?.menuTitle ?? AppCommandTitle.stop,
                isEnabled: r.instance.map { r.capabilities.isStopActionAvailable(on: $0) } ?? false,
                isApplicable: r.isApplicable(.stop) || r.isApplicable(.discardSavedState))
        case .cancelRestart:
            let offer = r.instance.flatMap { r.capabilities.cancelRestartOffer(for: $0) }
            return VMCommandPresentation(
                title: offer?.title ?? AppCommandTitle.cancelRestart, subtitle: offer?.reason,
                isEnabled: offer?.isEnabled ?? false, isApplicable: offer != nil)
        case .stopAnyway:
            return r.gated("Stop Anyway\u{2026}", .stopAnyway)
        case .restartAnyway:
            // Offered wherever Stop Anyway is: it is that stop, then a start.
            return r.gated("Restart Anyway\u{2026}", .stopAnyway)
        case .forceStop:
            return VMCommandPresentation(
                title: "Force Stop\u{2026}", isEnabled: r.isAvailable(.forceStop), isApplicable: r.hasVM)
        case .forceRestart:
            return VMCommandPresentation(
                title: "Force Restart\u{2026}", isEnabled: r.isAvailable(.forceStop), isApplicable: r.hasVM)
        case .takeSnapshot:
            return r.gated(AppCommandTitle.takeSnapshot + "\u{2026}", .takeSnapshot)
        case .togglePopOut:
            // `isDisplayDetached` (not window existence): a hidden (headless)
            // display has no window but still pops back *in*.
            return VMCommandPresentation(
                title: r.instance?.isDisplayDetached == true ? "Pop In Display" : "Pop Out Display",
                isEnabled: r.displayCommandIsAvailable(.togglePopOut, on: .menu),
                isApplicable: r.isApplicable(.togglePopOut))
        case .toggleFullscreen:
            return VMCommandPresentation(
                title: r.instance?.isInFullscreen == true ? "Exit Fullscreen Display" : "Fullscreen Display",
                isEnabled: r.displayCommandIsAvailable(.toggleFullscreen, on: .menu),
                isApplicable: r.isApplicable(.togglePopOut))
        case .rename:
            return VMCommandPresentation(
                title: AppCommandTitle.rename, isEnabled: r.isAvailable(.rename), isApplicable: r.hasVM)
        case .clone:
            return VMCommandPresentation(
                title: r.preferences.cloneMenuItems(for: r.instance?.configuration).primary.title,
                isEnabled: r.isAvailable(.clone), isApplicable: r.hasVM)
        case .cloneAlternate:
            let alternate = r.preferences.cloneMenuItems(for: r.instance?.configuration).alternate
            return VMCommandPresentation(
                title: alternate?.title ?? "", isEnabled: r.isAvailable(.clone), isApplicable: r.hasVM,
                isHidden: alternate == nil)
        case .showInFinder:
            return VMCommandPresentation(
                title: AppCommandTitle.showInFinder, isEnabled: r.isAvailable(.showInFinder), isApplicable: r.hasVM)
        case .moveToTrash:
            return VMCommandPresentation(
                title: AppCommandTitle.moveToTrash + "\u{2026}", isEnabled: r.isAvailable(.delete),
                isApplicable: r.hasVM)
        case .deleteImmediately:
            return VMCommandPresentation(
                title: "Delete Immediately\u{2026}", isEnabled: r.isAvailable(.delete), isApplicable: r.hasVM)
        case .copyGuestClipboardToMac:
            return r.clipboardCommand(ReservedShortcut.copyGuestClipboardToMac.commandTitle, .copyGuestClipboardToMac)
        case .copyMacClipboardToGuest:
            return r.clipboardCommand(ReservedShortcut.copyMacClipboardToGuest.commandTitle, .copyMacClipboardToGuest)
        case .toggleClipboardPassthrough:
            let isOn = r.instance?.configuration.clipboardPassthroughEnabled ?? false
            return VMCommandPresentation(
                title: "Automatic Clipboard Passthrough",
                isEnabled: r.instance.map {
                    r.capabilities.isAvailable(
                        VMConfigurationKeyRegistry.clipboardPassthrough, writing: String(!isOn), on: $0)
                } ?? false,
                isApplicable: r.hasVM, isOn: isOn)
        case .showGuestAgentStatus:
            return r.gated("Guest Agent Status", .showGuestAgentStatus)
        case .toggleGuestAgentDisk:
            guard let instance = r.instance else {
                return VMCommandPresentation(
                    title: GuestAgentDiskControl.unavailableTitle, isEnabled: false, isApplicable: false)
            }
            let model = GuestAgentDiskControl.model(for: instance, in: r.capabilities)
            return VMCommandPresentation(
                title: model.title, isEnabled: model.isEnabled, isApplicable: r.isApplicable(.toggleGuestAgentDisk))
        case .revertToSnapshot(let snapshot):
            return r.gated(snapshot.name + "\u{2026}", .revertToSnapshot)
        case .attachUSBAccessory(_, let name):
            return VMCommandPresentation(
                title: name, isEnabled: r.isAvailable(.editUSBAccessories),
                isApplicable: r.isApplicable(.editUSBAccessories), isOn: false)
        case .detachUSBAccessory(_, _, let name):
            return VMCommandPresentation(
                title: name, isEnabled: r.isAvailable(.editUSBAccessories),
                isApplicable: r.isApplicable(.editUSBAccessories), isOn: true)
        case .startOrResume, .showDisplayWindow, .toggleSettingsPane:
            return nil
        }
    }
}

extension Reading {
    /// A clipboard command, its subtitle saying why it is unavailable where the
    /// VM's settings or guest agent are why.
    fileprivate func clipboardCommand(_ title: String, _ capability: VMCapability) -> VMCommandPresentation {
        var presentation = gated(title, capability)
        presentation.subtitle = instance.flatMap { capabilities.clipboardCommandsGap(on: $0) }?.reason
        return presentation
    }
}

// MARK: - Toolbars and the display placeholder

/// The tooltips of the toolbar items.
private enum ToolTip {
    static let start = "Start the virtual machine"
    static let resume = "Resume the virtual machine"
    static let install = "Download macOS and start the installation"
    static let resumeInstall = "Resume the interrupted download and install macOS"
    static let download = "Download the installer image and start the virtual machine"
    static let resumeDownload = "Resume the interrupted installer image download"
    static let pause = "Pause the virtual machine"
    static let restart = "Restart the virtual machine"
    static let stopAnyway = "Shut macOS down without waiting for apps"
    static let restartAnyway = "Restart macOS without waiting for apps"
    static let suspend = "Suspend the virtual machine"
    static let takeSnapshot = "Take a snapshot of the virtual machine"
    static let copyToMac = "Copy the guest\u{2019}s clipboard to the Mac\u{2019}s"
    static let copyToGuest = "Copy the Mac\u{2019}s clipboard to the guest\u{2019}s"
    static let popOut = "Open display in a separate window"
    static let popIn = "Return display to the main window"
    static let fullscreen = "Enter fullscreen display"
    static let exitFullscreen = "Exit fullscreen display"
    static let showSettings = "Show settings for this VM"
    static let showDisplay = "Return to the VM display"
    static let clone = "Clone the selected virtual machine"
    static let showInFinder = "Reveal the virtual machine bundle in Finder"
    static let moveToTrash = "Move the selected virtual machine to the Trash"
}

extension VMCommand {
    @MainActor
    fileprivate func controlPresentation(
        _ r: Reading, surface: VMCommandSurface
    ) -> VMCommandPresentation? {
        let onToolbar = surface != .displayPlaceholder
        let inLibrary = surface == .libraryToolbar
        switch self {
        case .startOrResume:
            return onToolbar ? r.playControl() : nil
        case .pause:
            return onToolbar
                ? r.gated(AppCommandTitle.pause, .pause, symbol: "pause.fill", toolTip: ToolTip.pause) : nil
        case .stop:
            return onToolbar ? r.stopControl() : nil
        case .restart:
            return onToolbar
                ? r.gated(AppCommandTitle.restart, .restart, symbol: "arrow.clockwise", toolTip: ToolTip.restart)
                : nil
        case .stopAnyway:
            return onToolbar
                ? r.gated("Stop Anyway", .stopAnyway, symbol: "power", toolTip: ToolTip.stopAnyway) : nil
        case .restartAnyway:
            // Offered wherever Stop Anyway is: it is that stop, then a start.
            return onToolbar
                ? r.gated(
                    "Restart Anyway", .stopAnyway, symbol: "arrow.clockwise.circle", toolTip: ToolTip.restartAnyway)
                : nil
        case .suspend:
            return onToolbar
                ? r.gated(AppCommandTitle.suspend, .suspend, symbol: "moon.zzz.fill", toolTip: ToolTip.suspend) : nil
        case .takeSnapshot:
            return onToolbar
                ? r.gated(
                    AppCommandTitle.takeSnapshot, .takeSnapshot, symbol: "clock.arrow.circlepath",
                    toolTip: ToolTip.takeSnapshot)
                : nil
        case .copyGuestClipboardToMac:
            return onToolbar
                ? r.clipboardControl(
                    "Copy to Mac", .copyGuestClipboardToMac, symbol: "laptopcomputer.and.arrow.down",
                    toolTip: ToolTip.copyToMac)
                : nil
        case .copyMacClipboardToGuest:
            return onToolbar
                ? r.clipboardControl(
                    "Copy to Guest", .copyMacClipboardToGuest, symbol: "display.and.arrow.down",
                    toolTip: ToolTip.copyToGuest)
                : nil
        case .togglePopOut:
            let isDetached = r.instance?.isDisplayDetached == true
            return VMCommandPresentation(
                title: isDetached ? "Pop In" : "Pop Out", toolTip: isDetached ? ToolTip.popIn : ToolTip.popOut,
                symbol: isDetached ? "pip.enter" : "pip.exit", paletteLabel: "Pop Out",
                isEnabled: r.displayCommandIsAvailable(.togglePopOut, on: surface),
                isApplicable: r.isApplicable(.togglePopOut))
        case .toggleFullscreen:
            let isInFullscreen = r.instance?.isInFullscreen == true
            return VMCommandPresentation(
                title: isInFullscreen ? "Exit Fullscreen" : "Fullscreen",
                toolTip: isInFullscreen ? ToolTip.exitFullscreen : ToolTip.fullscreen,
                symbol: isInFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                paletteLabel: "Fullscreen", isEnabled: r.displayCommandIsAvailable(.toggleFullscreen, on: surface),
                isApplicable: r.isApplicable(.togglePopOut))
        case .showDisplayWindow:
            return surface == .displayPlaceholder
                ? VMCommandPresentation(title: "Show Display", isEnabled: r.hasVM, isApplicable: r.hasVM) : nil
        case .toggleSettingsPane:
            guard inLibrary else { return nil }
            // The runtime label flips between Show and Hide Settings; the
            // customization palette needs a stable name.
            let inSettingsMode = r.instance?.detailPaneMode == .settings
            return r.gated(
                inSettingsMode ? "Hide Settings" : "Show Settings", .toggleSettingsPane,
                symbol: inSettingsMode ? "gearshape.fill" : "gearshape",
                toolTip: inSettingsMode ? ToolTip.showDisplay : ToolTip.showSettings, paletteLabel: "Settings")
        case .clone:
            return inLibrary
                ? r.gated(
                    AppCommandTitle.clone, .clone, symbol: "plus.square.on.square", toolTip: ToolTip.clone) : nil
        case .showInFinder:
            // SF Symbols reserves `finder` for referring to the Finder;
            // AppKit's own reveal image (`NSRevealFreestanding`) is a
            // magnifying glass, which Search shows.
            return inLibrary
                ? r.gated(
                    AppCommandTitle.showInFinder, .showInFinder, symbol: "finder", toolTip: ToolTip.showInFinder)
                : nil
        case .moveToTrash:
            return inLibrary
                ? r.gated(AppCommandTitle.moveToTrash, .delete, symbol: "trash", toolTip: ToolTip.moveToTrash) : nil
        case .start, .startInRecovery, .resume, .cancelRestart, .forceStop, .forceRestart, .rename, .cloneAlternate,
            .deleteImmediately, .toggleClipboardPassthrough, .showGuestAgentStatus, .toggleGuestAgentDisk,
            .revertToSnapshot, .attachUSBAccessory, .detachUSBAccessory:
            return nil
        }
    }
}

extension Reading {
    /// The play control: Start, Resume, or the install and download forms a
    /// pending setup gives Start.
    fileprivate func playControl() -> VMCommandPresentation {
        guard let instance else {
            return VMCommandPresentation(
                title: AppCommandTitle.start, toolTip: ToolTip.start, symbol: "play.fill", isEnabled: false,
                isApplicable: false)
        }
        // Labels answer what a command is called for this VM, which is what its
        // own state admits — so they read applicability while the enablement
        // reads availability.
        let canResume = capabilities.isApplicable(.resume, to: instance)
        // `startAction` triggers on the pending setup context (not status), so
        // an .error retry also gets the setup-flavored labels.
        let startAction = instance.startAction
        let title: String
        let toolTip: String
        switch startAction {
        case .install:
            title = startAction.label
            toolTip = ToolTip.install
        case .resumeInstall:
            title = startAction.label
            toolTip = ToolTip.resumeInstall
        case .download:
            title = startAction.label
            toolTip = ToolTip.download
        case .resumeDownload:
            title = startAction.label
            toolTip = ToolTip.resumeDownload
        case .start where canResume:
            title = AppCommandTitle.resume
            toolTip = ToolTip.resume
        case .start:
            title = startAction.label
            toolTip = ToolTip.start
        }
        return VMCommandPresentation(
            title: title, toolTip: toolTip, symbol: "play.fill",
            isEnabled: isAvailable(.start) || isAvailable(.resume),
            isApplicable: isApplicable(.start) || canResume)
    }

    /// The stop control, named for what the VM's stop slot does.
    fileprivate func stopControl() -> VMCommandPresentation {
        guard let instance else {
            return VMCommandPresentation(
                title: AppCommandTitle.stop, toolTip: VMInstance.StopAction.stop.toolTip, symbol: "stop.fill",
                isEnabled: false, isApplicable: false)
        }
        let action = capabilities.stopAction(for: instance)
        let isEnabled = capabilities.isStopActionAvailable(on: instance)
        // Said again at every reading rather than only when the label moves: a
        // VM reaches its baseline without the label moving, and the disabled
        // control's tooltip is the only place that says why it went quiet.
        return VMCommandPresentation(
            title: action.toolbarLabel,
            toolTip: isEnabled ? action.toolTip : Self.disabledStopToolTip(for: instance),
            symbol: "stop.fill", isEnabled: isEnabled,
            isApplicable: isApplicable(.stop) || isApplicable(.discardSavedState))
    }

    /// A clipboard control, its tooltip saying why one is unavailable where the
    /// VM's settings or guest agent are why.
    fileprivate func clipboardControl(
        _ title: String, _ capability: VMCapability, symbol: String, toolTip: String
    ) -> VMCommandPresentation {
        let gap = instance.flatMap { capabilities.clipboardCommandsGap(on: $0) }
        return gated(title, capability, symbol: symbol, toolTip: gap?.reason ?? toolTip)
    }

    /// Why the stop control is disabled, for the one state whose reason the
    /// user cannot read off the label: an Ephemeral VM resting on its baseline
    /// keeps the "Revert to Baseline" title and simply stops responding.
    ///
    /// Every other disabled state is one where a stop is plainly not on offer —
    /// a stopped VM, a bundle still being written — so those keep the control's
    /// own description.
    private static func disabledStopToolTip(for instance: VMInstance) -> String {
        guard let baseline = instance.ephemeralBaselineSnapshot,
            instance.isRestingAtEphemeralBaseline
        else { return VMInstance.StopAction.stop.toolTip }
        return "Already at \u{201C}\(baseline.name)\u{201D}"
    }
}

// MARK: - Stop slot wording

extension VMInstance.StopAction {
    /// Menu title; the two confirming variants take the ellipsis.
    fileprivate var menuTitle: String {
        switch self {
        case .stop: AppCommandTitle.stop
        case .discardSavedState: "Discard Saved State\u{2026}"
        case .revertToBaseline: "Revert to Baseline\u{2026}"
        }
    }

    /// Toolbar label — the menu title without the trailing ellipsis, which is a
    /// menu-only convention.
    fileprivate var toolbarLabel: String {
        switch self {
        case .stop: AppCommandTitle.stop
        case .discardSavedState: "Discard Saved State"
        case .revertToBaseline: "Revert to Baseline"
        }
    }

    /// Toolbar tooltip for the slot while it can be invoked.
    fileprivate var toolTip: String {
        switch self {
        case .stop: "Stop the virtual machine"
        case .discardSavedState: "Discard the virtual machine's saved state"
        case .revertToBaseline: "Return the virtual machine to its baseline snapshot"
        }
    }
}
