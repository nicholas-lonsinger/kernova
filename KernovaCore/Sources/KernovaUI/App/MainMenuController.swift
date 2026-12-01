import Cocoa
import KernovaCommandModel
import KernovaCore
import KernovaLogging

/// The one owner of the menu bar: its construction, the rebuilds an opening menu
/// asks for, and the validation that decides every VM command's title and
/// enablement.
///
/// The `@objc` actions the items name stay on `AppDelegate` — every call site
/// dispatches them nil-target down the responder chain, which this controller is
/// not part of. Those actions act on the VM ``target(of:)`` names.
@MainActor
final class MainMenuController: NSObject, NSMenuDelegate {
    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "MainMenu")

    private let viewModel: VMLibraryViewModel
    /// App-wide preferences, read for the clone alternate's title.
    private var preferences: AppPreferences { viewModel.preferences }
    /// The app's windows: the VM the working window shows, and the library
    /// window whose sidebar the View menu's section items read and act on
    /// while it is on screen.
    private let windows: AppWindowRegistry

    /// The application menu, retained so its quit section can be rebuilt when it opens.
    private var appMenu: NSMenu?
    /// The separator opening the app menu's quit section, retained so the
    /// rebuild owns every item after it — including the alternate AppKit adds
    /// beside a `terminate:` item titled "Quit …". The quit section is the app
    /// menu's tail by macOS convention, so everything past this separator is the
    /// whole section.
    private var appMenuQuitSectionStart: NSMenuItem?

    /// The Edit menu, retained so the reserved shortcuts the user has on can be
    /// shown on it.
    private var editMenu: NSMenu?
    /// Shows the reserved shortcuts on ``editMenu`` again whenever the user
    /// turns one on or off.
    private var reservedShortcutsObservation: ObservationLoop?

    /// The Virtual Machine menu, retained so its opening can refresh the revert
    /// submenu that decides one of its items' enablement.
    private var virtualMachineMenu: NSMenu?
    /// That menu's "Revert to Snapshot" submenu, retained so it can be rebuilt
    /// from the target VM's manifest when it opens.
    private var revertSnapshotMenu: NSMenu?
    /// What that submenu currently lists, so an open that would produce
    /// identical items skips the rebuild.
    private var revertSnapshotMenuModel: RevertSnapshotMenuModel?

    /// The "USB Device" submenu, retained so it can be rebuilt from the live
    /// accessory list when it opens. `nil` in a process that cannot pass
    /// accessories through, whose item has no submenu.
    private var usbAccessoryMenu: NSMenu?
    /// What that submenu currently lists, for the reason
    /// ``revertSnapshotMenuModel`` exists.
    private var usbAccessoryMenuModel: USBAccessoryMenuModel?

    /// The View menu, retained so its opening can rebuild its sidebar items.
    private var viewMenu: NSMenu?
    /// Builds the View menu's sidebar items from the rows the sidebar's
    /// header menus are built from. A pick that edits the library section's
    /// options sets them on the library, which holds them whether or not a
    /// library window is open; every other pick is the library sidebar's.
    private lazy var sidebarMenu = SidebarViewMenu(viewModel: viewModel) { [weak self] command in
        guard let self else { return }
        if case .editOptions(let edit) = command {
            viewModel.library.editSidebarOptions(edit)
        } else {
            windows.librarySidebar?.perform(command)
        }
    }
    /// The separator closing the View menu's sidebar items, which are every
    /// item before it. The section leads the menu so the items AppKit appends
    /// to a View menu stay clear of it.
    private var viewMenuSidebarSectionEnd: NSMenuItem?

    /// The Window menu, retained so the presence check reads this controller's
    /// own menu.
    private var windowsMenu: NSMenu?
    /// The Services menu AppKit fills, retained for the `NSApp` handoff.
    private var servicesMenu: NSMenu?
    /// The Help menu, retained for the `NSApp` handoff.
    private var helpMenu: NSMenu?

    /// Value snapshot of the revert submenu's rendered contents.
    private struct RevertSnapshotMenuModel: Equatable {
        let instanceID: UUID?
        let snapshots: [VMSnapshot]
        let isEnabled: Bool
    }

    /// Value snapshot of the USB submenu's rendered contents.
    private struct USBAccessoryMenuModel: Equatable {
        let instanceID: UUID?
        let attached: [USBAccessorySummary]
        let available: [USBAccessorySummary]
        let isEnabled: Bool
    }

    init(
        viewModel: VMLibraryViewModel,
        windows: AppWindowRegistry
    ) {
        self.viewModel = viewModel
        self.windows = windows
    }

    // MARK: - Command Target

    /// The VM a command no item names acts on: the one the working window
    /// shows (``AppWindowRegistry/workingInstance``), `nil` — every VM
    /// command disabled — when it shows none.
    var activeInstance: VMInstance? { windows.workingInstance }

    /// The VM a nil-target action acts on: the one the sending item names, else
    /// ``activeInstance``.
    ///
    /// The sidebar's context menu dispatches its display toggles down the
    /// responder chain, and its row is not always the key window's VM — naming
    /// the VM on the item is what keeps the click acting on the row it came
    /// from. Every other sender carries none and gets the working-window rule.
    func target(of sender: Any?) -> VMInstance? {
        target(of: sender, workingInstance: activeInstance)
    }

    /// ``target(of:)`` with the working window's VM given: the one the sending
    /// item names, else `workingInstance`.
    private func target(of sender: Any?, workingInstance: VMInstance?) -> VMInstance? {
        (sender as? NSMenuItem)?.representedObject as? VMInstance ?? workingInstance
    }

    // MARK: - Quit Section

    // MARK: - Menu Updates

    /// AppKit also calls this while it matches a key equivalent against the
    /// menu bar — "If the delegate doesn't define this method, the menu is
    /// populated to find out if any items have a matching key equivalent"
    /// (`NSMenuDelegate.menuHasKeyEquivalent(_:for:target:action:)`) — so it
    /// runs on keystrokes that open no menu: every rebuild here holds whether
    /// or not it runs then, and reads only what the app holds in memory.
    func menuNeedsUpdate(_ menu: NSMenu) {
        update(menu, workingInstance: activeInstance)
    }

    /// ``menuNeedsUpdate(_:)`` for `menu`, with `workingInstance` as the VM the
    /// working window shows.
    func update(_ menu: NSMenu, workingInstance: VMInstance?) {
        if menu === viewMenu {
            rebuildViewMenuSidebarSection()
        } else if menu === appMenu {
            // Re-derive the quit section so a Settings toggle flip is reflected on
            // the next open.
            rebuildAppMenuQuitItems()
        } else if menu === revertSnapshotMenu {
            rebuildRevertSnapshotMenu(menu, for: workingInstance)
        } else if menu === usbAccessoryMenu {
            rebuildUSBAccessoryMenu(menu, for: workingInstance)
        } else if menu === virtualMachineMenu {
            if let revertSnapshotMenu { rebuildRevertSnapshotMenu(revertSnapshotMenu, for: workingInstance) }
            if let usbAccessoryMenu { rebuildUSBAccessoryMenu(usbAccessoryMenu, for: workingInstance) }
        }
    }

    /// Rebuilds the View menu's sidebar items from the library's options and
    /// the library sidebar as they stand: the sections' expansion and the
    /// selected row's section are offered only while a library window is on
    /// screen.
    private func rebuildViewMenuSidebarSection() {
        guard let viewMenu, let sectionEnd = viewMenuSidebarSectionEnd else { return }
        let end = viewMenu.index(of: sectionEnd)
        guard end >= 0 else {
            Self.logger.log(.fault, "View menu sidebar-section separator is not in the View menu")
            assertionFailure("View menu sidebar-section separator is not in the View menu")
            return
        }
        for _ in 0..<end { viewMenu.removeItem(at: 0) }
        let sidebar = windows.librarySidebar
        let expansion = sidebar?.sectionExpansion ?? []
        let values = SidebarViewMenu.values(of: viewModel)
        let items = sidebarMenu.menuBarItems(
            options: viewModel.sidebarOptions, values: values,
            hasCollapsedSection: expansion.contains(false), hasExpandedSection: expansion.contains(true),
            selectedGroup: sidebar?.selectedGroupMenu(values: values))
        for (index, item) in items.enumerated() { viewMenu.insertItem(item, at: index) }
    }

    /// The Virtual Machine menu's "USB Device" item: a submenu of the live
    /// accessories where this process can pass them through, and otherwise
    /// dimmed, its subtitle naming what passthrough needs.
    private func makeUSBAccessoryItem() -> NSMenuItem {
        let item = NSMenuItem(title: USBAccessoryMenu.title, action: nil, keyEquivalent: "")
        if let gap = viewModel.usbPassthroughGap {
            // With no action and no submenu, the menu's autoenabling dims it.
            item.subtitle = gap.reason
            return item
        }
        let menu = NSMenu(title: USBAccessoryMenu.title)
        menu.delegate = self
        item.submenu = menu
        usbAccessoryMenu = menu
        rebuildUSBAccessoryMenu(menu, for: activeInstance)
        return item
    }

    /// Rebuilds the USB submenu from the accessories macOS has assigned to
    /// Kernova and the ones `instance` already holds, unless they are what it
    /// already lists.
    private func rebuildUSBAccessoryMenu(_ menu: NSMenu, for instance: VMInstance?) {
        // Both listings come from the command core, so the menu offers exactly
        // what an attach would accept — the held-accessory filter lives at the
        // enforcement point, not here.
        let available = (try? viewModel.commandsLeavingEditsOpen.availableUSBAccessories()) ?? []
        let attached =
            instance.flatMap { try? viewModel.commandsLeavingEditsOpen.usbAccessories(of: .id($0.id)) } ?? []
        let model = USBAccessoryMenuModel(
            instanceID: instance?.id,
            attached: attached,
            available: available,
            isEnabled: instance.map {
                viewModel.capabilities.isAvailable(.editUSBAccessories, on: $0)
            } ?? false)
        guard model != usbAccessoryMenuModel else { return }
        usbAccessoryMenuModel = model
        USBAccessoryMenu.rebuild(
            menu, for: instance, attached: attached, available: available,
            isEnabled: model.isEnabled, target: nil,
            attachAction: #selector(AppDelegate.attachUSBAccessory(_:)),
            detachAction: #selector(AppDelegate.detachUSBAccessory(_:)))
    }

    /// Rebuilds the revert submenu from `instance`'s snapshots, unless they
    /// are what it already lists.
    ///
    /// The model alone answers for the submenu because every item in it is one
    /// this rebuild wrote — AppKit injects nothing into a submenu it does not
    /// own.
    private func rebuildRevertSnapshotMenu(_ menu: NSMenu, for instance: VMInstance?) {
        let model = RevertSnapshotMenuModel(
            instanceID: instance?.id,
            snapshots: instance?.snapshotManifest.ordered ?? [],
            isEnabled: instance.map {
                viewModel.capabilities.isAvailable(.revertToSnapshot, on: $0)
            } ?? false)
        guard model != revertSnapshotMenuModel else { return }
        revertSnapshotMenuModel = model
        // nil target: the responder chain resolves the action to the app
        // delegate, like every other command in this menu bar.
        SnapshotRevertMenu.rebuild(
            menu, for: instance, isEnabled: model.isEnabled, target: nil,
            action: #selector(AppDelegate.revertToSnapshot(_:)))
    }

    /// Brings the app menu's quit section to ``AppMenuQuitItem/items(downgradesQuitToGUIClose:)`` for the current
    /// mode, by the least mutation that gets there.
    ///
    /// The section is swept, not rebuilt: the installed items are walked in
    /// order against the model, an item matching the next unclaimed model entry
    /// is left exactly where it is, and only an item no entry claims is removed.
    /// A full teardown happens solely when that pass ends with model entries
    /// unplaced — a preference flip, or a section too scrambled to salvage.
    ///
    /// AppKit re-attaches its own "Quit and Keep Windows" alternate beside the
    /// `terminate:` item as a steady state, so the section is *routinely*
    /// longer than the model and a rebuild-on-any-difference would fire on
    /// every open. Removing the unclaimed alternate is what takes ⌥⌘Q back for
    /// the true quit, and it costs the modeled items nothing.
    private func rebuildAppMenuQuitItems() {
        guard let appMenu, let sectionStart = appMenuQuitSectionStart else { return }
        // The preference is read live here, not captured, so a Settings flip is
        // reflected on the next open.
        let model = AppMenuQuitItem.items(
            downgradesQuitToGUIClose: viewModel.keepInMenuBarOnQuit)

        let sectionStartIndex = appMenu.index(of: sectionStart)
        guard sectionStartIndex >= 0 else {
            Self.logger.log(.fault, "App menu quit-section separator is not in the app menu")
            assertionFailure("App menu quit-section separator is not in the app menu")
            return
        }

        // The quit section is the app menu's tail, so everything past the
        // separator is what the model has to account for.
        var placed = 0
        var index = sectionStartIndex + 1
        while index < appMenu.numberOfItems {
            guard let item = appMenu.item(at: index) else { break }
            if placed < model.count, model[placed].matches(item) {
                placed += 1
                index += 1
            } else {
                appMenu.removeItem(at: index)
            }
        }
        // Every entry placed, in order, means the section now *is* the model:
        // the sweep kept nothing else.
        guard placed < model.count else { return }

        while appMenu.numberOfItems > sectionStartIndex + 1 {
            appMenu.removeItem(at: appMenu.numberOfItems - 1)
        }
        for quitItem in model {
            // nil target throughout: `terminate:` resolves to NSApp, funneling
            // through `applicationShouldTerminate`'s gate, and
            // `quitCompletely:` to the app delegate at the responder chain's
            // tail.
            let item = NSMenuItem(
                title: quitItem.title, action: quitItem.selector,
                keyEquivalent: quitItem.keyEquivalent)
            item.keyEquivalentModifierMask = quitItem.keyEquivalentModifierMask
            appMenu.addItem(item)
        }
    }

    // MARK: - Reserved Shortcuts

    /// Puts on ``editMenu`` the reserved shortcuts the user has on, now and on
    /// every change.
    ///
    /// Pushed rather than applied in `menuNeedsUpdate(_:)`:
    /// `NSMenu.performKeyEquivalent(with:)` on an installed main menu matched an
    /// item's stale key equivalent without calling that method (observed on
    /// macOS 27.2), and ``ReservedShortcutCatcher`` reads the items directly.
    private func observeReservedShortcuts() {
        applyReservedShortcuts()
        reservedShortcutsObservation = observeRecurring(
            track: { [weak self] in _ = self?.viewModel.disabledReservedShortcuts },
            apply: { [weak self] in self?.applyReservedShortcuts() })
    }

    private func applyReservedShortcuts() {
        guard let editMenu else { return }
        ReservedShortcut.apply(in: editMenu, disabled: viewModel.disabledReservedShortcuts)
    }

    // MARK: - Menu Validation

    /// The capability a menu selector performs, or `nil` for an app-level
    /// command no VM's state gates.
    ///
    /// Selectors are AppKit's vocabulary, so the mapping lives here rather than
    /// in the headless catalog.
    static func capability(for action: Selector?) -> VMCapability? {
        switch action {
        case #selector(AppDelegate.startVM(_:)): .start
        case #selector(AppDelegate.startVMInRecovery(_:)): .startInRecovery
        case #selector(AppDelegate.pauseVM(_:)): .pause
        case #selector(AppDelegate.resumeVM(_:)): .resume
        // Suspended VMs have no live VM to stop — `stopVM(_:)` routes them to
        // the discard-saved-state confirmation instead, so the menu bar's one
        // stop item covers both capabilities and is validated against both.
        case #selector(AppDelegate.stopVM(_:)): .stop
        // Suspended is excluded: the retitled stop item ("Discard Saved
        // State…") is the one surface for that action, and two enabled items
        // must not alias one action under two names.
        case #selector(AppDelegate.forceStopVM(_:)): .forceStop
        case #selector(AppDelegate.stopAnywayVM(_:)): .stopAnyway
        case #selector(AppDelegate.restartVM(_:)): .restart
        // Each restart is offered where the stop it takes is.
        case #selector(AppDelegate.restartAnywayVM(_:)): .stopAnyway
        case #selector(AppDelegate.forceRestartVM(_:)): .forceStop
        case #selector(AppDelegate.saveVM(_:)): .suspend
        case #selector(AppDelegate.takeSnapshot(_:)): .takeSnapshot
        case #selector(AppDelegate.renameVM(_:)): .rename
        // Same gate for the primary and its ⌥-alternate, in both pairs.
        case #selector(AppDelegate.cloneVM(_:)), #selector(AppDelegate.cloneVMAlternate(_:)): .clone
        case #selector(AppDelegate.deleteVM(_:)), #selector(AppDelegate.deleteImmediatelyVM(_:)):
            .delete
        case #selector(AppDelegate.showVMInFinder(_:)): .showInFinder
        case #selector(AppDelegate.copyGuestClipboardToMac(_:)): .copyGuestClipboardToMac
        case #selector(AppDelegate.copyMacClipboardToGuest(_:)): .copyMacClipboardToGuest
        case #selector(AppDelegate.showGuestAgentStatus(_:)): .showGuestAgentStatus
        case #selector(AppDelegate.toggleGuestAgentDisk(_:)): .toggleGuestAgentDisk
        case #selector(AppDelegate.attachUSBAccessory(_:)),
            #selector(AppDelegate.detachUSBAccessory(_:)):
            .editUSBAccessories
        case #selector(AppDelegate.togglePopOut(_:)): .togglePopOut
        case #selector(AppDelegate.toggleFullscreen(_:)): .toggleFullscreen
        case #selector(AppDelegate.toggleSettingsPane(_:)): .toggleSettingsPane
        default: nil
        }
    }

    /// Decides `menuItem`'s enablement and, for the commands whose wording
    /// depends on state, retitles it.
    func validate(_ menuItem: NSMenuItem) -> Bool {
        validate(menuItem, workingInstance: activeInstance)
    }

    /// ``validate(_:)`` with `workingInstance` as the VM the working window
    /// shows.
    func validate(_ menuItem: NSMenuItem, workingInstance: VMInstance?) -> Bool {
        if menuItem.action == #selector(AppDelegate.toggleClipboardPassthrough(_:)) {
            return validatePassthrough(menuItem, target: target(of: menuItem, workingInstance: workingInstance))
        }
        // App-level commands — New, Show Library, Open VMs Folder, Check Config
        // Files, Quit Completely — are never gated on the selection, or a selected import
        // still copying would disable the GUI's only full-quit affordance.
        guard let capability = Self.capability(for: menuItem.action) else { return true }

        // The wording a missing selection still sets, applied before the
        // selection guard so none strands the last selection's: the
        // guest-agent item's title is part of what it reports (see
        // `unavailableTitle`), the Clone items name the preference, a
        // clipboard command's subtitle says why it is unavailable, and the
        // restart slot reads Cancel Restart only while a restart is owed.
        let target = self.target(of: menuItem, workingInstance: workingInstance)
        switch menuItem.action {
        case #selector(AppDelegate.restartVM(_:)):
            menuItem.title = (target.map { viewModel.capabilities.restartAction(for: $0) } ?? .restart).title
        case #selector(AppDelegate.copyGuestClipboardToMac(_:)), #selector(AppDelegate.copyMacClipboardToGuest(_:)):
            menuItem.subtitle = target.flatMap { viewModel.capabilities.clipboardCommandsGap(on: $0) }?.reason
        case #selector(AppDelegate.toggleGuestAgentDisk(_:)):
            menuItem.title = GuestAgentDiskControl.unavailableTitle
        case #selector(AppDelegate.cloneVM(_:)):
            menuItem.title = preferences.cloneMenuItems(for: target?.configuration).primary.title
        case #selector(AppDelegate.cloneVMAlternate(_:)):
            let alternate = preferences.cloneMenuItems(for: target?.configuration).alternate
            menuItem.isHidden = alternate == nil
            if let alternate { menuItem.title = alternate.title }
        default:
            break
        }

        guard let instance = target else { return false }
        let isAvailable = viewModel.capabilities.isAvailable(capability, on: instance)

        switch menuItem.action {
        case #selector(AppDelegate.startVM(_:)):
            // Install-flavored title for pending-install VMs.
            menuItem.title = instance.startAction.label
        case #selector(AppDelegate.stopVM(_:)):
            // The title names what this VM's stop does, which is what its own
            // state admits; enablement is the availability read beside it.
            menuItem.title = viewModel.capabilities.stopAction(for: instance).menuTitle
            return viewModel.capabilities.isStopActionAvailable(on: instance)
        case #selector(AppDelegate.restartVM(_:)):
            // Enabled by what the slot performs.
            let capabilities = viewModel.capabilities
            return capabilities.isAvailable(capabilities.restartAction(for: instance).capability, on: instance)
        case #selector(AppDelegate.toggleGuestAgentDisk(_:)):
            let model = GuestAgentDiskControl.model(for: instance, in: viewModel.capabilities)
            menuItem.title = model.title
            return model.isEnabled
        case #selector(AppDelegate.togglePopOut(_:)):
            // `isDisplayDetached` (not window existence): a hidden (headless)
            // display has no window but still pops back *in*.
            menuItem.title = instance.isDisplayDetached ? "Pop In Display" : "Pop Out Display"
        case #selector(AppDelegate.toggleFullscreen(_:)):
            menuItem.title =
                instance.isInFullscreen ? "Exit Fullscreen Display" : "Fullscreen Display"
        default:
            break
        }
        return isAvailable
    }

    /// Checks the passthrough item when `instance` runs passthrough, enabled while a write flipping it takes.
    private func validatePassthrough(_ menuItem: NSMenuItem, target instance: VMInstance?) -> Bool {
        guard let instance else {
            menuItem.state = .off
            return false
        }
        let key = VMConfigurationKeyRegistry.clipboardPassthrough
        // A guest the key does not apply to has no passthrough to show as on.
        let isOn = key.applies(instance.configuration) && instance.configuration.clipboardPassthroughEnabled
        menuItem.state = isOn ? .on : .off
        return viewModel.capabilities.isAvailable(key, writing: String(!isOn), on: instance)
    }

    // MARK: - Main Menu

    /// Builds the menu bar and installs it, with the four application-level menus
    /// AppKit resolves by reference.
    func install() {
        let mainMenu = makeMainMenu()
        NSApp.servicesMenu = servicesMenu
        NSApp.windowsMenu = windowsMenu
        NSApp.helpMenu = helpMenu
        NSApp.mainMenu = mainMenu
    }

    /// Constructs the whole menu bar, retaining the menus whose opening this
    /// controller answers for. Writes nothing to `NSApp`.
    func makeMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        // Application menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "About Kernova", action: #selector(AppDelegate.showAboutPanel(_:)),
            keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(
            withTitle: "Settings…", action: #selector(AppDelegate.showSettings(_:)),
            keyEquivalent: ",")
        settingsItem.keyEquivalentModifierMask = [.command]
        appMenu.addItem(.separator())
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        servicesItem.submenu = servicesMenu
        self.servicesMenu = servicesMenu
        appMenu.addItem(servicesItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Kernova", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthersItem = appMenu.addItem(
            withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(
            withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        let quitSectionStart = NSMenuItem.separator()
        appMenu.addItem(quitSectionStart)
        // The quit section is built dynamically per mode; `menuNeedsUpdate`
        // rebuilds it, so build it once now for the first open.
        self.appMenuQuitSectionStart = quitSectionStart
        self.appMenu = appMenu
        appMenu.delegate = self
        rebuildAppMenuQuitItems()
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // File menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(
            withTitle: AppCommandTitle.newVirtualMachine + "\u{2026}", action: #selector(AppDelegate.newVM(_:)),
            keyEquivalent: "n")
        fileMenu.addItem(.separator())
        // "Open … Folder" (a Finder window of the contents), not "Show in Finder",
        // which reveals an item selected in its parent — and "VMs Folder", not
        // "Library", which the Window menu already uses for the main window.
        fileMenu.addItem(
            withTitle: "Open VMs Folder", action: #selector(AppDelegate.openVMsFolder(_:)),
            keyEquivalent: "")
        fileMenu.addItem(
            withTitle: "Check Config Files\u{2026}", action: #selector(AppDelegate.checkConfigFiles(_:)),
            keyEquivalent: "")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // Edit menu
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        for item in ClipboardCommandMenu.items() { editMenu.addItem(item) }
        editMenu.addItem(.separator())
        // A guest display that captures system keys (System Key Forwarding
        // Always, the default, or Full Screen Only in full screen) receives ⌘F
        // first. Otherwise this item takes ⌘F before the display's keyDown sees
        // it, even while disabled (measured on macOS 27.0), and the guest's own
        // Find is out of reach: accepted, for the standard Find shortcut.
        editMenu.addItem(
            withTitle: "Find VM…", action: #selector(AppDelegate.findVM(_:)), keyEquivalent: "f")
        self.editMenu = editMenu
        observeReservedShortcuts()
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // View menu
        // Nil-target standard `NSWindow` actions resolve against the key window's
        // responder chain, so AppKit retitles and disables these items itself.
        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        let sidebarSectionEnd = NSMenuItem.separator()
        viewMenu.addItem(sidebarSectionEnd)
        self.viewMenu = viewMenu
        viewMenuSidebarSectionEnd = sidebarSectionEnd
        viewMenu.delegate = self
        rebuildViewMenuSidebarSection()
        let toggleToolbarItem = viewMenu.addItem(
            withTitle: "Show Toolbar",
            action: #selector(NSWindow.toggleToolbarShown(_:)),
            keyEquivalent: "t"
        )
        toggleToolbarItem.keyEquivalentModifierMask = [.command, .option]
        viewMenu.addItem(
            withTitle: "Customize Toolbar…",
            action: #selector(NSWindow.runToolbarCustomizationPalette(_:)),
            keyEquivalent: ""
        )
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        // Virtual Machine menu
        let vmMenuItem = NSMenuItem()
        let vmMenu = NSMenu(title: "Virtual Machine")
        vmMenu.addItem(
            withTitle: AppCommandTitle.start, action: #selector(AppDelegate.startVM(_:)), keyEquivalent: "r")
        // The ⌥⌘R shortcut is shared with "Resume" — unambiguous because a VM is
        // never both stopped and paused, and recovery precedes Resume in menu order.
        let recoveryItem = vmMenu.addItem(
            withTitle: "Start in Recovery Mode…",
            action: #selector(AppDelegate.startVMInRecovery(_:)), keyEquivalent: "r")
        recoveryItem.keyEquivalentModifierMask = [.command, .option]
        let pauseItem = vmMenu.addItem(
            withTitle: AppCommandTitle.pause, action: #selector(AppDelegate.pauseVM(_:)), keyEquivalent: "p")
        pauseItem.keyEquivalentModifierMask = [.command, .option]
        let resumeItem = vmMenu.addItem(
            withTitle: AppCommandTitle.resume, action: #selector(AppDelegate.resumeVM(_:)), keyEquivalent: "r")
        resumeItem.keyEquivalentModifierMask = [.command, .option]
        // Every power command is listed, with nothing behind Option, so each
        // can be found here; validation disables what the VM does not take.
        for (title, action) in [
            (AppCommandTitle.stop, #selector(AppDelegate.stopVM(_:))),
            ("Stop Anyway…", #selector(AppDelegate.stopAnywayVM(_:))),
            ("Force Stop…", #selector(AppDelegate.forceStopVM(_:))),
            (AppCommandTitle.restart, #selector(AppDelegate.restartVM(_:))),
            ("Restart Anyway…", #selector(AppDelegate.restartAnywayVM(_:))),
            ("Force Restart…", #selector(AppDelegate.forceRestartVM(_:))),
        ] {
            vmMenu.addItem(withTitle: title, action: action, keyEquivalent: "")
        }
        vmMenu.addItem(.separator())
        let saveItem = vmMenu.addItem(
            withTitle: AppCommandTitle.suspend, action: #selector(AppDelegate.saveVM(_:)), keyEquivalent: "s")
        saveItem.keyEquivalentModifierMask = [.command, .option]
        // "Take Snapshot…" gathers input (the sheet's name and notes), so the
        // ellipsis is HIG-correct here.
        let takeSnapshotItem = vmMenu.addItem(
            withTitle: AppCommandTitle.takeSnapshot + "\u{2026}", action: #selector(AppDelegate.takeSnapshot(_:)),
            keyEquivalent: "s")
        takeSnapshotItem.keyEquivalentModifierMask = [.command, .shift]
        let revertItem = NSMenuItem(title: SnapshotRevertMenu.title, action: nil, keyEquivalent: "")
        let revertMenu = NSMenu(title: SnapshotRevertMenu.title)
        // Rebuilt from the target VM's manifest whenever this submenu or the
        // menu holding it opens — the latter because AppKit decides the parent
        // item's enablement from the submenu's contents, before the submenu
        // itself is ever asked to update.
        revertMenu.delegate = self
        revertItem.submenu = revertMenu
        revertSnapshotMenu = revertMenu
        // Seeded so the parent item is never a live entry onto an empty submenu.
        rebuildRevertSnapshotMenu(revertMenu, for: activeInstance)
        vmMenu.addItem(revertItem)
        vmMenu.addItem(makeUSBAccessoryItem())
        vmMenu.delegate = self
        virtualMachineMenu = vmMenu
        vmMenu.addItem(.separator())
        let popOutItem = vmMenu.addItem(
            withTitle: "Pop Out Display",
            action: #selector(AppDelegate.togglePopOut(_:)),
            keyEquivalent: "o"
        )
        popOutItem.keyEquivalentModifierMask = [.command, .shift]
        let fullscreenItem = vmMenu.addItem(
            withTitle: "Fullscreen Display",
            action: #selector(AppDelegate.toggleFullscreen(_:)),
            keyEquivalent: "f"
        )
        fullscreenItem.keyEquivalentModifierMask = [.command, .shift]
        vmMenu.addItem(.separator())
        // No ellipsis on "Rename": it starts an inline edit on the sidebar row (like
        // Finder's single-item Rename), not a dialog.
        vmMenu.addItem(
            withTitle: AppCommandTitle.rename, action: #selector(AppDelegate.renameVM(_:)), keyEquivalent: "")
        let cloneItems = preferences.cloneMenuItems(for: nil)
        vmMenu.addItem(
            withTitle: cloneItems.primary.title, action: #selector(AppDelegate.cloneVM(_:)),
            keyEquivalent: "d")
        // Clones as the other outcome. Always visible, like Start in Recovery
        // Mode: this menu shows advanced actions plainly, reserving
        // ⌥-alternates for irreversible ones. `validate(_:)` re-reads both
        // titles on every menu open, so a setting change or a VM offering one
        // outcome is picked up. The ⌥⌘D key equivalent is eclipsed by the
        // system's Dock-hiding hotkey; the item fires from the pointer.
        let cloneAlternateItem = vmMenu.addItem(
            withTitle: cloneItems.alternate?.title ?? "",
            action: #selector(AppDelegate.cloneVMAlternate(_:)),
            keyEquivalent: "d")
        cloneAlternateItem.keyEquivalentModifierMask = [.command, .option]
        vmMenu.addItem(
            withTitle: AppCommandTitle.showInFinder, action: #selector(AppDelegate.showVMInFinder(_:)),
            keyEquivalent: "")
        vmMenu.addItem(.separator())
        // "Move to Trash…" gathers input (the delete sheet lets the user pick which
        // external files to remove too), so the ellipsis is HIG-correct here.
        let deleteItem = vmMenu.addItem(
            withTitle: AppCommandTitle.moveToTrash + "\u{2026}", action: #selector(AppDelegate.deleteVM(_:)),
            keyEquivalent: "\u{08}")
        deleteItem.keyEquivalentModifierMask = [.command]
        // ⌥-alternate, Finder's idiom for this pair: it is irreversible, so it stays
        // tucked behind Option rather than one slip from the pointer.
        let deleteImmediatelyItem = vmMenu.addItem(
            withTitle: "Delete Immediately…",
            action: #selector(AppDelegate.deleteImmediatelyVM(_:)), keyEquivalent: "\u{08}")
        deleteImmediatelyItem.keyEquivalentModifierMask = [.command, .option]
        deleteImmediatelyItem.isAlternate = true
        vmMenu.addItem(.separator())
        // No ellipsis: the window it opens asks for nothing.
        vmMenu.addItem(
            withTitle: "Guest Agent Status", action: #selector(AppDelegate.showGuestAgentStatus(_:)),
            keyEquivalent: "")
        // Title is a placeholder — `validate(_:)` retitles per agent status and
        // attach state on every menu open.
        vmMenu.addItem(
            NSMenuItem(
                title: GuestAgentDiskControl.unavailableTitle,
                action: #selector(AppDelegate.toggleGuestAgentDisk(_:)),
                keyEquivalent: ""
            ))
        vmMenuItem.submenu = vmMenu
        mainMenu.addItem(vmMenuItem)

        // Window menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        let showLibraryItem = NSMenuItem(
            title: "Show Library",
            action: #selector(AppDelegate.showLibrary(_:)),
            keyEquivalent: "0"
        )
        windowMenu.addItem(showLibraryItem)
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        windowsMenu = windowMenu
        windowMenu.delegate = self
        mainMenu.addItem(windowMenuItem)

        // Help menu
        let helpMenuItem = NSMenuItem()
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(withTitle: "Kernova Help", action: #selector(NSApplication.showHelp(_:)), keyEquivalent: "?")
        helpMenuItem.submenu = helpMenu
        self.helpMenu = helpMenu
        mainMenu.addItem(helpMenuItem)

        return mainMenu
    }
}

// MARK: - Quit Section

extension AppMenuQuitItem {
    /// The selector the built item carries. Both dispatch nil-target:
    /// `terminate:` so the responder chain resolves it to `NSApp` and the
    /// `applicationShouldTerminate` gate, `quitCompletely:` so it resolves
    /// to the app delegate at the chain's tail.
    @MainActor var selector: Selector {
        switch action {
        case .terminateThroughGate: #selector(NSApplication.terminate(_:))
        case .quitCompletely: #selector(AppDelegate.quitCompletely(_:))
        }
    }

    var keyEquivalentModifierMask: NSEvent.ModifierFlags {
        usesOptionModifier ? [.command, .option] : [.command]
    }

    /// Whether `item` is what this model builds — the whole of it, so an
    /// item AppKit injected or altered never passes for a modeled one.
    @MainActor func matches(_ item: NSMenuItem) -> Bool {
        item.title == title && item.action == selector
            && item.keyEquivalent == keyEquivalent
            && item.keyEquivalentModifierMask == keyEquivalentModifierMask
    }
}
