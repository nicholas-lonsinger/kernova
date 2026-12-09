import AppKit
import KernovaAgentCore
import KernovaAppKitShared
import KernovaLogging

/// Owns the agent's menu-bar `NSStatusItem` and its dropdown.
///
/// Clipboard and log enablement are host-driven, so the menu reflects state
/// rather than offering switches that would fight host policy. Dynamic lines are
/// rebuilt on `menuNeedsUpdate` from the closures supplied at init; the icon is
/// updated live so it tracks state while the menu is closed.
///
/// It shows nothing of a clipboard transfer: the Mac shows every one, with its
/// Cancel, and names every refusal the guest's clipboard raises.
@MainActor
final class AgentStatusItemController: NSObject, NSMenuDelegate {
    private static let logger = KernovaLogger(
        subsystem: "app.kernova.macosagent", category: "AgentStatusItem")

    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    private let connectionState: () -> HostConnectionState
    private let logForwardingEnabled: () -> Bool
    private let clipboardActivity: () -> ClipboardActivity
    private let onQuit: () -> Void

    /// Whether the dropdown is currently on screen, which `NSMenu` doesn't
    /// expose.
    private var isMenuOpen = false

    /// The status item's popover slot, which holds the dropdown detached while
    /// a paste here holds the main thread: menu tracking entered then holds the
    /// paste until the menu closes, so a click then opens nothing.
    private lazy var calloutSlot = TransientStatusItemPopover(
        statusItem: statusItem, menu: menu,
        isDropdownOpen: { [weak self] in self?.isMenuOpen ?? false })

    init(
        connectionState: @escaping () -> HostConnectionState,
        logForwardingEnabled: @escaping () -> Bool,
        clipboardActivity: @escaping () -> ClipboardActivity,
        onQuit: @escaping () -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.connectionState = connectionState
        self.logForwardingEnabled = logForwardingEnabled
        self.clipboardActivity = clipboardActivity
        self.onQuit = onQuit
        super.init()

        menu.delegate = self
        menu.autoenablesItems = false
        calloutSlot.attachDropdown()
        setIcon()
    }

    // MARK: - Icon

    /// Updates the menu-bar icon to reflect a connection-state change.
    ///
    /// Takes no state: each change is hopped to main through its own task, with
    /// no ordering guarantee, so the current state is re-read instead.
    func connectionStateChanged() {
        setIcon()
    }

    private static func symbolName(for state: HostConnectionState) -> String {
        switch state {
        case .connected:
            return "antenna.radiowaves.left.and.right"
        case .connecting:
            return "antenna.radiowaves.left.and.right.slash"
        }
    }

    private func setIcon() {
        let name = Self.symbolName(for: connectionState())
        guard
            let image = NSImage(
                systemSymbolName: name, accessibilityDescription: "Kernova Guest Agent")
        else {
            Self.logger.log(.fault, "Missing SF Symbol '\(name, privacy: .public)' for status item")
            assertionFailure("Missing SF Symbol '\(name)'")
            statusItem.button?.image = nil
            statusItem.button?.title = "K"
            return
        }
        image.isTemplate = true
        statusItem.button?.title = ""
        statusItem.button?.image = image
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        addInfoItem(AgentMenuText.hostStatusLine(connectionState()))

        let statusMenuItem = NSMenuItem(
            title: AgentMenuText.statusSubmenu(), action: nil, keyEquivalent: "")
        let statusMenu = NSMenu()
        statusMenu.autoenablesItems = false
        addInfoItem(AgentMenuText.logForwardingLine(logForwardingEnabled()), to: statusMenu)
        addInfoItem(AgentMenuText.clipboardLine(clipboardActivity()), to: statusMenu)
        statusMenuItem.submenu = statusMenu
        menu.addItem(statusMenuItem)

        menu.addItem(.separator())

        let about = NSMenuItem(
            title: AgentMenuText.about(), action: #selector(aboutTapped), keyEquivalent: "")
        about.target = self
        menu.addItem(about)

        let quit = NSMenuItem(
            title: AgentMenuText.quit(), action: #selector(quitTapped), keyEquivalent: "")
        quit.target = self
        menu.addItem(quit)
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
    }

    // MARK: - About

    /// Opens the standard AppKit About panel.
    ///
    /// The agent is an `.accessory` app and is never already active, so it must
    /// be activated first or the panel opens behind the frontmost app.
    @objc private func aboutTapped() {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
        #if DEBUG
        let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        options[.version] = buildNumber.isEmpty ? "Debug" : "\(buildNumber) | Debug"
        #endif
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    // MARK: - Helpers

    /// Appends a disabled, non-actionable line to `destination`, defaulting to
    /// the main dropdown.
    private func addInfoItem(_ title: String, to destination: NSMenu? = nil) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        (destination ?? menu).addItem(item)
    }

    @objc private func quitTapped() {
        onQuit()
    }
}
