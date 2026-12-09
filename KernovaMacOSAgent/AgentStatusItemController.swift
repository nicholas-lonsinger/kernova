import AppKit
import KernovaAgentCore
import KernovaAppKitShared
import KernovaLogging
import KernovaTransferProgress

/// Owns the agent's menu-bar `NSStatusItem` and its dropdown.
///
/// Clipboard and log enablement are host-driven, so the menu reflects state
/// rather than offering switches that would fight host policy. Dynamic lines are
/// rebuilt on `menuNeedsUpdate` from the closures supplied at init; the icon is
/// updated live so it tracks state while the menu is closed.
///
/// The agent's pastes show as the host's transfers do, from its one reporter: a
/// progress ring on the icon, the readout with its Cancel atop the dropdown and
/// in the status item's callout, and a paste that failed in the callout and
/// atop the dropdown while its failure stands. The Mac names every refusal the
/// guest's clipboard raises.
@MainActor
final class AgentStatusItemController: NSObject, NSMenuDelegate {
    private static let logger = KernovaLogger(
        subsystem: "app.kernova.macosagent", category: "AgentStatusItem")

    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    private let connectionState: () -> HostConnectionState
    private let logForwardingEnabled: () -> Bool
    private let clipboardActivity: () -> ClipboardActivity
    private let transfers: ClipboardTransferReporter
    private let onQuit: () -> Void

    /// Whether the dropdown is currently on screen, which `NSMenu` doesn't
    /// expose.
    private var isMenuOpen = false

    /// The status item's popover slot, shared by the transfer readout's callout
    /// and the refusal notice.
    private lazy var calloutSlot = TransientStatusItemPopover(
        statusItem: statusItem, menu: menu,
        isDropdownOpen: { [weak self] in self?.isMenuOpen ?? false })

    /// The dropdown readout, its reveal in the callout, and the callout a click
    /// shows while a paste holds the main thread.
    private lazy var readout = ClipboardProgressStatusItemPresenter(
        menu: menu, slot: calloutSlot, onCancel: { [weak self] id in self?.cancelTransfer(id) })

    init(
        connectionState: @escaping () -> HostConnectionState,
        logForwardingEnabled: @escaping () -> Bool,
        clipboardActivity: @escaping () -> ClipboardActivity,
        transfers: ClipboardTransferReporter,
        onQuit: @escaping () -> Void
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.connectionState = connectionState
        self.logForwardingEnabled = logForwardingEnabled
        self.clipboardActivity = clipboardActivity
        self.transfers = transfers
        self.onQuit = onQuit
        super.init()

        menu.delegate = self
        menu.autoenablesItems = false
        calloutSlot.attachDropdown()
        transfers.onReportChanged = { [weak self] in self?.transferReportChanged($0) }
        transfers.onRefusalChanged = { [weak self] in self?.refusalChanged($0) }
        // Builds the readout, whose presenter is what a click during a held paste reaches.
        transferReportChanged(transfers.report)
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
        statusItem.button?.image = readout.ringed(image)
    }

    // MARK: - Transfers

    private func transferReportChanged(_ report: ClipboardTransferReport) {
        readout.apply(report)
        setIcon()
    }

    /// Stops the operation the readout on screen was rendered for.
    private func cancelTransfer(_ id: ClipboardTransferOperationID) {
        guard !transfers.cancel(id) else { return }
        Self.logger.log(.notice, "Cancel found no live transfer for the readout it was shown on")
    }

    /// Shows the failed paste that now stands as a callout on the status item,
    /// as an error: up until the user clicks it or the status item, or it stops
    /// standing. This guest's user is waiting on the paste, and its failure
    /// produces no other signal in the guest — the paste yields nothing — so
    /// the line is shown rather than left for the next time the dropdown
    /// opens. The dropdown keeps the same line while it stands, which is the
    /// fallback when the status item can't carry the callout.
    private func refusalChanged(_ refusal: ClipboardTransferRefusal?) {
        calloutSlot.failuresChanged()
        guard let refusal, let line = AgentMenuText.refusalLine(refusal) else { return }
        let lifetime = CalloutLifetime.error(
            announcement: line, stands: { [transfers] in transfers.report.refusal == refusal })
        if case .skipped(let reason) = calloutSlot.show(AgentNoticeViewController(line: line), as: lifetime) {
            Self.logger.log(.info, "Transfer notice skipped — \(String(describing: reason), privacy: .public)")
            return
        }
        Self.logger.log(.info, "Showing a transfer notice")
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Opening the dropdown means the user came looking — the readout and
        // the refusal's line are in the menu below.
        calloutSlot.dismiss()

        menu.removeAllItems()

        readout.insertItemsIfActive()

        // A refusal is what the callout announced, so it reads at the top level
        // while it stands; the latest activity is state the Status submenu
        // holds.
        if let refusal = transfers.report.refusal, let line = AgentMenuText.refusalLine(refusal) {
            addInfoItem(line)
            menu.addItem(.separator())
        }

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
