import Cocoa
import KernovaAppKitShared
import KernovaCore
import KernovaKit
import KernovaLogging
import KernovaTransferProgress

/// Shared toolbar logic for VM window controllers.
///
/// Creates and manages the lifecycle, suspend, clipboard, transfers and display
/// toolbar items that appear in both the main window and per-VM display windows. Each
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
        /// Transfers: a ring while the VM's transfers move, and the popover
        /// listing them.
        let transfersID: NSToolbarItem.Identifier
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
            configuration.transfersID,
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
                configuration.transfersID,
                configuration.popOutID,
                configuration.settingsToggleID,
            ].compactMap { $0 })
    }

    private let configuration: Configuration
    private let capabilities: VMCapabilityCatalog
    private let instanceProvider: () -> VMInstance?

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "VMToolbarManager")

    // MARK: - Transfers state

    /// The VM whose transfer report the Transfers item and its popover show; weak so it never keeps an instance
    /// alive, and identity-compared to re-arm the observation only on a real selection swap.
    private weak var transfersInstance: VMInstance?
    /// The window whose toolbar holds the Transfers item, which its popover is shown in.
    private weak var transfersWindow: NSWindow?
    private var transfersObservation: ObservationLoop?
    /// The look the Transfers item was last given, so a report change that leaves it alone redraws nothing.
    private var transfersLook: TransfersLook?
    private let transfersPopover = PopoverPresenter()
    /// The popover's content while it is up; let go when it closes.
    private var transfersContent: VMTransfersViewController?

    // MARK: - Tooltip Constants

    private static let startToolTip = "Start the virtual machine"
    private static let resumeToolTip = "Resume the virtual machine"
    private static let installToolTip = "Download macOS and start the installation"
    private static let resumeInstallToolTip = "Resume the interrupted download and install macOS"
    private static let downloadToolTip = "Download the installer image and start the virtual machine"
    private static let resumeDownloadToolTip = "Resume the interrupted installer image download"
    private static let pauseToolTip = "Pause the virtual machine"
    private static let restartToolTip = "Restart the virtual machine"
    private static let stopAnywayToolTip = "Shut macOS down without waiting for apps"
    private static let restartAnywayToolTip = "Restart macOS without waiting for apps"
    private static let saveStateToolTip = "Suspend the virtual machine"
    private static let takeSnapshotToolTip = "Take a snapshot of the virtual machine"
    private static let copyToMacToolTip = "Copy the guest\u{2019}s clipboard to the Mac\u{2019}s"
    private static let copyToGuestToolTip = "Copy the Mac\u{2019}s clipboard to the guest\u{2019}s"
    private static let transfersLabel = "Transfers"
    private static let transfersSymbol = "arrow.up.arrow.down"
    private static let noTransfersToolTip = "No transfers"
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
        transfersPopover.onClose = { [weak self] in
            guard let self, !self.transfersPopover.isShown else { return }
            self.transfersContent = nil
        }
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
                    .systemSymbol("arrow.clockwise", accessibilityDescription: AppCommandTitle.restart),
                ],
                selectionMode: .momentary,
                labels: [
                    AppCommandTitle.start, AppCommandTitle.pause, AppCommandTitle.stop, AppCommandTitle.restart,
                ],
                target: self,
                action: #selector(lifecycleAction(_:))
            )
            group.label = "State Controls"
            // AppKit's collapsed form of a momentary group is a pull-down with no title, image, tooltip or
            // accessibility label, and `.automatic` switches to it before any item reaches the overflow menu
            // (measured on macOS 27.2.1 26B131).
            group.controlRepresentation = .expanded
            group.subitems[LifecycleSegment.play.rawValue].toolTip = Self.startToolTip
            group.subitems[LifecycleSegment.pause.rawValue].toolTip = Self.pauseToolTip
            group.subitems[LifecycleSegment.restart.rawValue].toolTip = Self.restartToolTip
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
            return makeBorderedItem(
                identifier: identifier, label: "Copy to Mac", symbol: "laptopcomputer.and.arrow.down",
                action: #selector(AppDelegate.copyGuestClipboardToMac(_:)), toolTip: Self.copyToMacToolTip)

        case configuration.copyToGuestID:
            return makeBorderedItem(
                identifier: identifier, label: "Copy to Guest", symbol: "display.and.arrow.down",
                action: #selector(AppDelegate.copyMacClipboardToGuest(_:)), toolTip: Self.copyToGuestToolTip)

        case configuration.transfersID:
            let item = makeBorderedItem(
                identifier: identifier, label: Self.transfersLabel, symbol: Self.transfersSymbol,
                action: #selector(transfersTapped(_:)), toolTip: Self.noTransfersToolTip)
            item.target = self
            // Enabled by the first update pass, which reads the VM's report.
            item.isEnabled = false
            return item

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
        // reaching one of these, and each one also feeds a label or a tooltip.
        _ = instance.lifecycle
        _ = instance.hasLiveVirtualMachine
        _ = instance.displayMode
        _ = instance.detailPaneMode
        _ = instance.startAction
    }

    /// Applies VM state to the items of `window`'s toolbar.
    func updateToolbarItems(in window: NSWindow) {
        guard let toolbar = window.toolbar else {
            Self.logger.log(.warning, "updateToolbarItems: the window has no toolbar — toolbar state will be stale")
            return
        }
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
        updateTransfersItem(in: window, instance: instance)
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
        group.subitems[LifecycleSegment.restart.rawValue].isEnabled = isAvailable(
            .restart, on: instance)
    }

    /// Enables each clipboard command's button, its tooltip saying why one is unavailable where the VM's
    /// settings or guest agent are why.
    private func updateClipboardItems(in toolbar: NSToolbar, instance: VMInstance?) {
        let gap = instance.flatMap { capabilities.clipboardCommandsGap(on: $0) }
        updateItem(
            in: toolbar, configuration.copyToMacID, isEnabled: isAvailable(.copyGuestClipboardToMac, on: instance)
        )?.toolTip = gap?.reason ?? Self.copyToMacToolTip
        updateItem(
            in: toolbar, configuration.copyToGuestID, isEnabled: isAvailable(.copyMacClipboardToGuest, on: instance)
        )?.toolTip = gap?.reason ?? Self.copyToGuestToolTip
    }

    // MARK: - Transfers

    /// What the Transfers item shows.
    private struct TransfersLook: Equatable {
        /// The fraction its ring shows, or `nil` for the glyph alone.
        let ring: Double?
        let isEnabled: Bool
        /// Holds nothing that moves with a transfer's progress, so it changes only when what the report lists
        /// does.
        let toolTip: String
        let marksRefusal: Bool
    }

    /// Points the Transfers item and its popover at `instance`, re-arming the observation of its report on a
    /// selection swap — so the item tracks transfers without re-running the whole toolbar update on every
    /// progress tick — and closing a popover that showed another VM's.
    private func updateTransfersItem(in window: NSWindow, instance: VMInstance?) {
        transfersWindow = window
        if instance !== transfersInstance {
            transfersInstance = instance
            transfersPopover.close()
            transfersObservation?.cancel()
            transfersObservation =
                instance == nil
                ? nil
                : observeRecurring(
                    track: { [weak self] in _ = self?.transfersInstance?.clipboardTransferReport },
                    apply: { [weak self] in self?.refreshTransfers() })
        }
        // A palette-added item is born with the factory look.
        transfersLook = nil
        refreshTransfers()
    }

    /// Shows the VM's report on the Transfers item, and in its popover while that is up: a popover whose VM is
    /// gone, or whose VM's report has nothing left to list, closes.
    private func refreshTransfers() {
        let instance = transfersInstance
        let report = instance?.clipboardTransferReport ?? .idle
        if transfersPopover.isShown {
            if let instance, report != .idle {
                transfersContent?.show(report, vmName: instance.name)
            } else {
                transfersPopover.close()
            }
        }

        guard let item = transfersItem else { return }
        let look = TransfersLook(
            ring: report.shown?.snapshot.fractionComplete,
            isEnabled: report != .idle,
            toolTip: Self.transfersToolTip(report, vmName: instance?.name),
            marksRefusal: report.refusal != nil)
        let previous = transfersLook
        guard look != previous else { return }
        transfersLook = look
        if look.ring != previous?.ring {
            let glyph = NSImage.systemSymbol(Self.transfersSymbol, accessibilityDescription: Self.transfersLabel)
            item.image = look.ring.map { glyph.withProgressRing(fraction: $0) } ?? glyph
        }
        item.isEnabled = look.isEnabled
        if item.toolTip != look.toolTip { item.toolTip = look.toolTip }
        if look.marksRefusal != previous?.marksRefusal { item.badge = look.marksRefusal ? .text("!") : nil }
    }

    /// The Transfers item's tooltip for `report`, the report of the VM named `vmName`: the shown transfer's
    /// headline and how many more run, else the standing refusal's headline.
    private static func transfersToolTip(_ report: ClipboardTransferReport, vmName: String?) -> String {
        if let shown = report.shown {
            let pending = ClipboardProgressFormat.pendingNote(count: report.pendingBehind)
            return [ClipboardProgressFormat.headline(shown), pending].compactMap(\.self).joined(separator: " — ")
        }
        if let refusal = report.refusal, let vmName {
            return ClipboardTransferWording.wording(for: refusal, vmName: vmName).headline
        }
        return noTransfersToolTip
    }

    /// The Transfers item in the window's toolbar, or `nil` when the user removed it.
    private var transfersItem: NSToolbarItem? {
        transfersWindow?.toolbar?.items.first { $0.itemIdentifier == configuration.transfersID }
    }

    /// Opens the popover listing the VM's transfers from the Transfers item, whatever sent the action, or closes it
    /// when it is up.
    @objc private func transfersTapped(_ sender: Any?) {
        if transfersPopover.isShown {
            transfersPopover.close()
            return
        }
        // The item disables once the report empties, but a click can land before it does.
        guard let instance = transfersInstance, instance.clipboardTransferReport != .idle,
            let window = transfersWindow, let item = transfersItem
        else { return }
        let content = VMTransfersViewController(
            onCancel: { [weak instance] id in
                guard let instance, !AppClipboardReadout.cancel(id, in: [instance]) else { return }
                Self.logger.log(.notice, "Cancel found no live transfer for the row it was shown on")
            },
            onClear: { [weak instance] refusal in instance?.dismissClipboardRefusal(refusal) })
        content.show(instance.clipboardTransferReport, vmName: instance.name)
        transfersContent = content
        transfersPopover.show(content: content, from: item, in: window)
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
