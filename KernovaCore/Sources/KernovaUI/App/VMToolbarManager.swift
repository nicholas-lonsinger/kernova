import Cocoa
import KernovaCore
import KernovaKit
import KernovaLogging
import KernovaTransferProgress

/// Shared toolbar logic for VM window controllers.
///
/// Creates and manages the lifecycle, suspend, clipboard and display toolbar
/// items that appear in both the main window and per-VM display windows. Each
/// window controller creates its own manager with a ``Configuration`` capturing
/// the per-controller differences and an `instanceProvider` closure that
/// resolves the current `VMInstance`.
@MainActor
final class VMToolbarManager: NSObject {
    struct Configuration {
        /// Toolbar item identifiers (different strings per controller to avoid AppKit conflicts).
        let lifecycleID: NSToolbarItem.Identifier
        /// Stop Anyway, offered in the customization palette only.
        let stopAnywayID: NSToolbarItem.Identifier
        /// Restart Anyway, offered in the customization palette only.
        let restartAnywayID: NSToolbarItem.Identifier
        let saveStateID: NSToolbarItem.Identifier
        /// Sits immediately after ``saveStateID`` with no space between, so the
        /// two capture-state actions share one glass capsule.
        let takeSnapshotID: NSToolbarItem.Identifier
        /// Copy Guest Clipboard to Mac, followed with no space by ``copyToGuestID``, the two sharing one capsule.
        let copyToMacID: NSToolbarItem.Identifier
        let copyToGuestID: NSToolbarItem.Identifier
        let popOutID: NSToolbarItem.Identifier
        let fullscreenID: NSToolbarItem.Identifier
        /// When non-nil, a gear-icon button that toggles the detail pane between the live
        /// display and the (read-only) settings form.
        let settingsToggleID: NSToolbarItem.Identifier?

        /// When `true`, the display buttons take the same capability gate every
        /// other item does.
        ///
        /// A display window's own toolbar sets it `false`: the window *is* the
        /// display, so Pop In and Fullscreen stay live through the transitional
        /// states that make an external display unusable from the library window.
        let gatesDisplayOnCapability: Bool
    }

    /// All shared toolbar item identifiers, for use in `NSToolbarDelegate` methods.
    var sharedItemIdentifiers: [NSToolbarItem.Identifier] {
        [
            configuration.lifecycleID,
            configuration.stopAnywayID,
            configuration.restartAnywayID,
            configuration.saveStateID,
            configuration.takeSnapshotID,
            configuration.copyToMacID,
            configuration.copyToGuestID,
            configuration.popOutID,
            configuration.fullscreenID,
            configuration.settingsToggleID,
        ].compactMap { $0 }
    }

    /// The shared items in default-layout order, less the palette-only Stop
    /// Anyway and Restart Anyway, with fixed spaces between the glass capsule
    /// clusters.
    ///
    /// Adjacent bordered items share one glass background and a fixed space
    /// separates them ([Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass)),
    /// so the spaces choose the groupings. An `NSToolbarItemGroup` always gets
    /// its own platter (measured on macOS 27.0 26A428), so the lifecycle group
    /// needs no space.
    var defaultItemIdentifiers: [NSToolbarItem.Identifier] {
        let clusterStarts = clusterStartIdentifiers
        let paletteOnly: Set = [configuration.stopAnywayID, configuration.restartAnywayID]
        return sharedItemIdentifiers.filter { !paletteOnly.contains($0) }.flatMap {
            clusterStarts.contains($0) ? [.space, $0] : [$0]
        }
    }

    /// The items that begin a new capsule cluster, i.e. the ones a fixed
    /// `.space` goes in front of in the default layout.
    private var clusterStartIdentifiers: Set<NSToolbarItem.Identifier> {
        Set(
            [
                configuration.copyToMacID,
                configuration.popOutID,
                configuration.settingsToggleID,
            ].compactMap { $0 })
    }

    private let configuration: Configuration
    private let capabilities: VMCapabilityCatalog
    private let instanceProvider: () -> VMInstance?

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "VMToolbarManager")

    // MARK: - Clipboard transfer-progress state

    /// The VM whose transfer report the clipboard buttons reflect; weak so it never keeps an instance alive, and
    /// identity-compared to re-arm the observation only on a real selection swap.
    private weak var clipboardObservedInstance: VMInstance?
    private weak var clipboardProgressToolbar: NSToolbar?
    private var clipboardProgressObservation: ObservationLoop?

    // MARK: - Tooltip Constants

    private static let startToolTip = "Start the virtual machine"
    private static let resumeToolTip = "Resume the virtual machine"
    private static let installToolTip = "Download macOS and start the installation"
    private static let resumeInstallToolTip = "Resume the interrupted download and install macOS"
    private static let downloadToolTip = "Download the installer image and start the virtual machine"
    private static let resumeDownloadToolTip = "Resume the interrupted installer image download"
    private static let pauseToolTip = "Pause the virtual machine"
    private static let stopAnywayToolTip = "Shut macOS down without waiting for apps"
    private static let restartAnywayToolTip = "Restart macOS without waiting for apps"
    private static let saveStateToolTip = "Suspend the virtual machine"
    private static let takeSnapshotToolTip = "Take a snapshot of the virtual machine"
    private static let copyToMacToolTip = "Copy the guest\u{2019}s clipboard to the Mac\u{2019}s"
    private static let copyToGuestToolTip = "Copy the Mac\u{2019}s clipboard to the guest\u{2019}s"
    private static let popOutToolTip = "Open display in a separate window"
    private static let popInToolTip = "Return display to the main window"
    private static let fullscreenToolTip = "Enter fullscreen display"
    private static let exitFullscreenToolTip = "Exit fullscreen display"

    /// Why the stop segment is disabled, for the one state whose reason the user
    /// cannot read off the label: an Ephemeral VM resting on its baseline keeps
    /// the "Revert to Baseline" title and simply stops responding.
    ///
    /// Every other disabled state is one where a stop is plainly not on offer —
    /// a stopped VM, a bundle still being written — so those keep the segment's
    /// own description.
    private static func disabledStopToolTip(for instance: VMInstance) -> String {
        guard let baseline = instance.ephemeralBaselineSnapshot,
            instance.isRestingAtEphemeralBaseline
        else { return VMInstance.StopAction.stop.toolTip }
        return "Already at \u{201C}\(baseline.name)\u{201D}"
    }
    private static let showSettingsToolTip = "Show settings for this VM"
    private static let showDisplayToolTip = "Return to the VM display"

    private enum LifecycleSegment: Int, CaseIterable {
        case play = 0, pause = 1, stop = 2, restart = 3
    }

    // MARK: - Init

    init(
        configuration: Configuration,
        capabilities: VMCapabilityCatalog,
        instanceProvider: @escaping () -> VMInstance?
    ) {
        self.configuration = configuration
        self.capabilities = capabilities
        self.instanceProvider = instanceProvider
        super.init()
        let ids = sharedItemIdentifiers
        assert(
            Set(ids).count == ids.count,
            "VMToolbarManager.Configuration identifiers must be distinct")
    }

    // MARK: - Item Factory

    /// Creates the `NSToolbarItem` for the given identifier, or returns `nil` if it is not
    /// a shared item managed by this manager.
    func makeToolbarItem(for identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        switch identifier {
        case configuration.lifecycleID:
            let group = NSToolbarItemGroup(
                itemIdentifier: identifier,
                images: [
                    .systemSymbol("play.fill", accessibilityDescription: AppCommandTitle.start),
                    .systemSymbol("pause.fill", accessibilityDescription: AppCommandTitle.pause),
                    .systemSymbol("stop.fill", accessibilityDescription: AppCommandTitle.stop),
                    .systemSymbol(Self.symbol(for: .restart), accessibilityDescription: AppCommandTitle.restart),
                ],
                selectionMode: .momentary,
                labels: [
                    AppCommandTitle.start, AppCommandTitle.pause, AppCommandTitle.stop, AppCommandTitle.restart,
                ],
                target: self,
                action: #selector(lifecycleAction(_:))
            )
            group.label = "State Controls"
            group.subitems[LifecycleSegment.play.rawValue].toolTip = Self.startToolTip
            group.subitems[LifecycleSegment.pause.rawValue].toolTip = Self.pauseToolTip
            group.subitems[LifecycleSegment.restart.rawValue].toolTip = VMInstance.RestartAction.restart.toolTip
            // Replaced on the first update pass, which reads the VM's own slot.
            group.subitems[LifecycleSegment.stop.rawValue].toolTip =
                VMInstance.StopAction.stop.toolTip
            group.autovalidates = false
            return group

        case configuration.stopAnywayID:
            return makeBorderedItem(
                identifier: identifier,
                label: "Stop Anyway",
                symbol: "power",
                action: #selector(AppDelegate.stopAnywayVM(_:)),
                toolTip: Self.stopAnywayToolTip
            )

        case configuration.restartAnywayID:
            return makeBorderedItem(
                identifier: identifier,
                label: "Restart Anyway",
                symbol: "arrow.clockwise.circle",
                action: #selector(AppDelegate.restartAnywayVM(_:)),
                toolTip: Self.restartAnywayToolTip
            )

        case configuration.saveStateID:
            return makeBorderedItem(
                identifier: identifier,
                label: AppCommandTitle.suspend,
                symbol: "moon.zzz.fill",
                action: #selector(AppDelegate.saveVM(_:)),
                toolTip: Self.saveStateToolTip
            )

        case configuration.takeSnapshotID:
            return makeBorderedItem(
                identifier: identifier,
                label: AppCommandTitle.takeSnapshot,
                symbol: "clock.arrow.circlepath",
                action: #selector(AppDelegate.takeSnapshot(_:)),
                toolTip: Self.takeSnapshotToolTip
            )

        case configuration.copyToMacID:
            return makeClipboardItem(
                identifier: identifier, label: "Copy to Mac", symbol: "laptopcomputer.and.arrow.down",
                action: #selector(AppDelegate.copyGuestClipboardToMac(_:)), toolTip: Self.copyToMacToolTip)

        case configuration.copyToGuestID:
            return makeClipboardItem(
                identifier: identifier, label: "Copy to Guest", symbol: "display.and.arrow.down",
                action: #selector(AppDelegate.copyMacClipboardToGuest(_:)), toolTip: Self.copyToGuestToolTip)

        case configuration.popOutID:
            return makeBorderedItem(
                identifier: identifier,
                label: "Pop Out",
                symbol: "pip.exit",
                action: #selector(AppDelegate.togglePopOut(_:)),
                toolTip: Self.popOutToolTip
            )

        case configuration.fullscreenID:
            return makeBorderedItem(
                identifier: identifier,
                label: "Fullscreen",
                symbol: "arrow.up.left.and.arrow.down.right",
                action: #selector(AppDelegate.toggleFullscreen(_:)),
                toolTip: Self.fullscreenToolTip
            )

        case configuration.settingsToggleID:
            let item = makeBorderedItem(
                identifier: identifier,
                label: "Show Settings",
                symbol: "gearshape",
                action: #selector(AppDelegate.toggleSettingsPane(_:)),
                toolTip: Self.showSettingsToolTip
            )
            // The runtime label flips between Show/Hide Settings; the customize
            // palette needs a stable name.
            item.paletteLabel = "Settings"
            return item

        default:
            return nil
        }
    }

    /// A clipboard command's item: view-backed, so the transfer bar is a real subview over the glyph rather than
    /// baked into the item's image. The nil target sends the action down the responder chain, as the bordered
    /// items do — from the overflow menu too: the entry AppKit synthesizes for a view-backed item carries the
    /// label and the button's glyph and fires the button's action (measured on macOS 27.0 26A428).
    private func makeClipboardItem(
        identifier: NSToolbarItem.Identifier, label: String, symbol: String, action: Selector, toolTip: String
    ) -> NSToolbarItem {
        let button = ClipboardToolbarButton(symbol: symbol, accessibilityDescription: label)
        button.action = action
        button.toolTip = toolTip
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.paletteLabel = label
        item.view = button
        item.autovalidates = false
        return item
    }

    // MARK: - Toolbar State Updates

    /// Reads every value ``updateToolbarItems(in:)`` derives item state from,
    /// for a host to call inside its observation `track:` closure.
    ///
    /// The read set lives beside the expressions it feeds so the two cannot
    /// drift.
    func trackItemState() {
        guard let instance = instanceProvider() else { return }
        for capability in VMCapability.allCases {
            _ = capabilities.isAvailable(capability, on: instance)
        }
        _ = capabilities.clipboardCommandsGap(on: instance)
        // Read unconditionally: a predicate above can short-circuit before
        // reaching one of these, and each one also feeds a label.
        _ = instance.status
        _ = instance.hasLiveVirtualMachine
        _ = instance.displayMode
        _ = instance.detailPaneMode
        _ = instance.startAction
        _ = instance.configuration.sharesClipboard
    }

    func updateToolbarItems(in toolbar: NSToolbar) {
        let instance = instanceProvider()
        if instance == nil {
            Self.logger.log(.debug, "updateToolbarItems: no instance available")
        }
        updateLifecycleGroup(in: toolbar, instance: instance)
        updateItem(
            in: toolbar, configuration.stopAnywayID,
            isEnabled: isAvailable(.stopAnyway, on: instance))
        // Offered where Stop Anyway is: it is that stop, then a start.
        updateItem(
            in: toolbar, configuration.restartAnywayID,
            isEnabled: isAvailable(.stopAnyway, on: instance))
        updateItem(
            in: toolbar, configuration.saveStateID, isEnabled: isAvailable(.suspend, on: instance))
        updateItem(
            in: toolbar, configuration.takeSnapshotID,
            isEnabled: isAvailable(.takeSnapshot, on: instance))
        updateClipboardItems(in: toolbar, instance: instance)
        updateDisplayItems(in: toolbar, instance: instance)
        updateSettingsToggleItem(in: toolbar, instance: instance)
    }

    /// The catalog read every item's enablement goes through, answering `false`
    /// for the no-selection case each of them shares.
    private func isAvailable(_ capability: VMCapability, on instance: VMInstance?) -> Bool {
        guard let instance else { return false }
        return capabilities.isAvailable(capability, on: instance)
    }

    /// The state-dependent presentation of an item that relabels with VM state
    /// (Pop Out ⇆ Pop In, Fullscreen ⇆ Exit Fullscreen, Show ⇆ Hide Settings).
    private struct ItemState {
        let label: String
        let symbol: String
        let toolTip: String
    }

    /// Applies enablement and, for an item that relabels with VM state, its
    /// label, image and tooltip.
    ///
    /// A `nil` identifier (an item this controller doesn't configure) or an item
    /// missing from the toolbar is a silent skip — the user may have removed it
    /// via customization.
    @discardableResult
    private func updateItem(
        in toolbar: NSToolbar,
        _ identifier: NSToolbarItem.Identifier?,
        isEnabled: Bool,
        state: ItemState? = nil
    ) -> NSToolbarItem? {
        guard let identifier,
            let item = toolbar.items.first(where: { $0.itemIdentifier == identifier })
        else { return nil }

        item.isEnabled = isEnabled

        // Guard reassignment behind the label check so no-op updates don't
        // trigger an AppKit redraw.
        if let state, item.label != state.label {
            item.label = state.label
            item.image = .systemSymbol(state.symbol, accessibilityDescription: state.label)
            item.toolTip = state.toolTip
        }
        return item
    }

    /// Pop Out and Fullscreen share one predicate, so one read answers both.
    private func displayItemsEnabled(for instance: VMInstance?) -> Bool {
        guard let instance else { return false }
        guard configuration.gatesDisplayOnCapability else { return true }
        return capabilities.isAvailable(.togglePopOut, on: instance)
    }

    private func updateLifecycleGroup(in toolbar: NSToolbar, instance: VMInstance?) {
        // Absence is legitimate — the user may have removed the item via toolbar
        // customization.
        guard let item = toolbar.items.first(where: { $0.itemIdentifier == configuration.lifecycleID })
        else { return }
        guard let group = item as? NSToolbarItemGroup, group.subitems.count == LifecycleSegment.allCases.count else {
            Self.logger.log(.warning, "updateLifecycleGroup: lifecycle group malformed — wrong type or subitem count")
            return
        }

        guard let instance else {
            group.subitems.forEach { $0.isEnabled = false }
            return
        }

        // Labels answer what a command is called for this VM, which is what its
        // own state admits — so they read applicability while the enablement
        // below reads availability.
        let canResume = capabilities.isApplicable(.resume, to: instance)
        // `startAction` triggers on the pending setup context (not status), so
        // an .error retry also gets the setup-flavored labels.
        let startAction = instance.startAction
        let playLabel: String
        let playToolTip: String
        switch startAction {
        case .install:
            playLabel = startAction.label
            playToolTip = Self.installToolTip
        case .resumeInstall:
            playLabel = startAction.label
            playToolTip = Self.resumeInstallToolTip
        case .download:
            playLabel = startAction.label
            playToolTip = Self.downloadToolTip
        case .resumeDownload:
            playLabel = startAction.label
            playToolTip = Self.resumeDownloadToolTip
        case .start where canResume:
            playLabel = AppCommandTitle.resume
            playToolTip = Self.resumeToolTip
        case .start:
            playLabel = startAction.label
            playToolTip = Self.startToolTip
        }

        let play = group.subitems[LifecycleSegment.play.rawValue]
        if play.label != playLabel {
            play.label = playLabel
            play.image = .systemSymbol("play.fill", accessibilityDescription: playLabel)
            play.toolTip = playToolTip
        }

        play.isEnabled = isAvailable(.start, on: instance) || isAvailable(.resume, on: instance)
        group.subitems[LifecycleSegment.pause.rawValue].isEnabled = isAvailable(
            .pause, on: instance)

        // The graceful stop excludes suspended, which the discard-saved-state
        // capability covers instead; the label names that consequence.
        let stop = group.subitems[LifecycleSegment.stop.rawValue]
        let stopAction = capabilities.stopAction(for: instance)
        let stopLabel = stopAction.toolbarLabel
        if stop.label != stopLabel {
            stop.label = stopLabel
            stop.image = .systemSymbol("stop.fill", accessibilityDescription: stopLabel)
        }
        // Re-read every pass rather than only on a label change: a VM reaches
        // its baseline without the label moving, and the disabled segment's
        // tooltip is the only place that says why it went quiet. Read from the
        // enablement rather than beside it, so the baseline comparison behind it
        // runs once a pass and only in the state that can answer yes.
        let isEnabled = capabilities.isStopActionAvailable(on: instance)
        stop.toolTip = isEnabled ? stopAction.toolTip : Self.disabledStopToolTip(for: instance)
        stop.isEnabled = isEnabled

        // Cancel Restart while a restart is owed, under a symbol of its own:
        // the toolbar shows icons only.
        let restart = group.subitems[LifecycleSegment.restart.rawValue]
        let restartAction = capabilities.restartAction(for: instance)
        if restart.label != restartAction.title {
            restart.label = restartAction.title
            restart.image = .systemSymbol(
                Self.symbol(for: restartAction), accessibilityDescription: restartAction.title)
            restart.toolTip = restartAction.toolTip
        }
        restart.isEnabled = isAvailable(restartAction.capability, on: instance)
    }

    private static func symbol(for action: VMInstance.RestartAction) -> String {
        switch action {
        case .restart: "arrow.clockwise"
        case .cancelRestart: "xmark"
        }
    }

    /// Enables each clipboard command's button, its tooltip saying why one is unavailable where the VM's
    /// settings or guest agent are why.
    private func updateClipboardItems(in toolbar: NSToolbar, instance: VMInstance?) {
        let gap = instance.flatMap { capabilities.clipboardCommandsGap(on: $0) }
        updateItem(
            in: toolbar, configuration.copyToMacID, isEnabled: isAvailable(.copyGuestClipboardToMac, on: instance)
        )?.view?.toolTip = gap?.reason ?? Self.copyToMacToolTip
        updateItem(
            in: toolbar, configuration.copyToGuestID, isEnabled: isAvailable(.copyMacClipboardToGuest, on: instance)
        )?.view?.toolTip = gap?.reason ?? Self.copyToGuestToolTip

        // Re-arm the transfer-progress observation onto the current VM, so the buttons' bars track in-flight
        // transfers without re-running the whole toolbar update on every chunk.
        if instance !== clipboardObservedInstance {
            clipboardObservedInstance = instance
            clipboardProgressToolbar = toolbar
            clipboardProgressObservation?.cancel()
            clipboardProgressObservation =
                instance == nil
                ? nil
                : observeRecurring(
                    track: { [weak self] in
                        guard let observed = self?.clipboardObservedInstance else { return }
                        _ = observed.clipboardTransferReport
                        // Read too, so flipping the toggle mid-transfer clears the bar instead of leaving it on a
                        // button the same flip disabled.
                        _ = observed.configuration.sharesClipboard
                    },
                    apply: { [weak self] in self?.refreshClipboardTransferBars() })
        }
        refreshClipboardTransferBars()
    }

    /// Shows a running transfer's fraction on the button of its direction: one into the Mac on Copy to Mac, one
    /// out of it on Copy to Guest.
    private func refreshClipboardTransferBars() {
        guard let toolbar = clipboardProgressToolbar else { return }
        func button(_ identifier: NSToolbarItem.Identifier) -> ClipboardToolbarButton? {
            toolbar.items.first { $0.itemIdentifier == identifier }?.view as? ClipboardToolbarButton
        }
        var running: ClipboardProgressSnapshot?
        // The bars ride buttons the clipboard toggle disables, so they say nothing while it is off — including
        // about a drop, which runs regardless and reports itself on the menu-bar status item instead.
        if clipboardObservedInstance?.configuration.sharesClipboard == true,
            case .running(let snapshot, _) = clipboardObservedInstance?.clipboardTransferReport
        {
            running = snapshot
        }
        button(configuration.copyToMacID)?.transferFraction =
            running?.direction == .inbound ? running?.fractionComplete : nil
        button(configuration.copyToGuestID)?.transferFraction =
            running?.direction == .outbound ? running?.fractionComplete : nil
    }

    private func updateSettingsToggleItem(in toolbar: NSToolbar, instance: VMInstance?) {
        let inSettingsMode = instance?.detailPaneMode == .settings
        updateItem(
            in: toolbar,
            configuration.settingsToggleID,
            // Only meaningful when there's an actual display to toggle away from;
            // in other states the settings form is already the only view.
            isEnabled: isAvailable(.toggleSettingsPane, on: instance),
            state: inSettingsMode
                ? ItemState(
                    label: "Hide Settings", symbol: "gearshape.fill",
                    toolTip: Self.showDisplayToolTip)
                : ItemState(
                    label: "Show Settings", symbol: "gearshape",
                    toolTip: Self.showSettingsToolTip)
        )
    }

    private func updateDisplayItems(in toolbar: NSToolbar, instance: VMInstance?) {
        let isEnabled = displayItemsEnabled(for: instance)
        updateItem(
            in: toolbar,
            configuration.popOutID,
            isEnabled: isEnabled,
            state: instance.map {
                $0.isDisplayDetached
                    ? ItemState(label: "Pop In", symbol: "pip.enter", toolTip: Self.popInToolTip)
                    : ItemState(label: "Pop Out", symbol: "pip.exit", toolTip: Self.popOutToolTip)
            }
        )
        updateItem(
            in: toolbar,
            configuration.fullscreenID,
            isEnabled: isEnabled,
            state: instance.map {
                $0.isInFullscreen
                    ? ItemState(
                        label: "Exit Fullscreen",
                        symbol: "arrow.down.right.and.arrow.up.left",
                        toolTip: Self.exitFullscreenToolTip)
                    : ItemState(
                        label: "Fullscreen",
                        symbol: "arrow.up.left.and.arrow.down.right",
                        toolTip: Self.fullscreenToolTip)
            }
        )
    }

    // MARK: - Actions

    @objc private func lifecycleAction(_ group: NSToolbarItemGroup) {
        guard let segment = LifecycleSegment(rawValue: group.selectedIndex) else {
            Self.logger.log(
                .warning,
                "lifecycleAction: unexpected selectedIndex \(group.selectedIndex, privacy: .public)")
            return
        }
        switch segment {
        case .play:
            if isAvailable(.resume, on: instanceProvider()) {
                NSApp.sendAction(#selector(AppDelegate.resumeVM(_:)), to: nil, from: nil)
            } else {
                NSApp.sendAction(#selector(AppDelegate.startVM(_:)), to: nil, from: nil)
            }
        case .pause:
            NSApp.sendAction(#selector(AppDelegate.pauseVM(_:)), to: nil, from: nil)
        case .stop:
            NSApp.sendAction(#selector(AppDelegate.stopVM(_:)), to: nil, from: nil)
        case .restart:
            NSApp.sendAction(#selector(AppDelegate.restartVM(_:)), to: nil, from: nil)
        }
    }

    // MARK: - Helpers

    /// Creates a bordered image-backed item — the standard single-button shape,
    /// which merges into a shared glass capsule with adjacent bordered items.
    private func makeBorderedItem(
        identifier: NSToolbarItem.Identifier,
        label: String,
        symbol: String,
        action: Selector,
        toolTip: String
    ) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = label
        item.paletteLabel = label
        item.image = .systemSymbol(symbol, accessibilityDescription: label)
        item.action = action
        item.toolTip = toolTip
        item.isBordered = true
        // Autovalidation fights the update methods' writes visibly here: the
        // items flicker when switching between stopped VMs.
        item.autovalidates = false
        return item
    }
}
