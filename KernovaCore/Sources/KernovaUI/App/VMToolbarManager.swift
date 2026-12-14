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
///
/// Every item but Transfers stands for a ``VMCommand``: it is made and updated
/// from the command's presentation on the manager's surface, and its click
/// performs the command on the window's own VM.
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
        /// When non-nil, Clone, offered in the customization palette only.
        let cloneID: NSToolbarItem.Identifier?
        /// When non-nil, Show in Finder, offered in the customization palette only.
        let showInFinderID: NSToolbarItem.Identifier?
        /// When non-nil, Move to Trash, offered in the customization palette only.
        let moveToTrashID: NSToolbarItem.Identifier?
        /// The window's own toolbar: ``VMCommandSurface/libraryToolbar`` or
        /// ``VMCommandSurface/displayWindowToolbar``.
        let surface: VMCommandSurface
    }

    /// Every item identifier this manager builds, in the customization
    /// palette's order, for use in `NSToolbarDelegate` methods.
    var itemIdentifiers: [NSToolbarItem.Identifier] {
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
            configuration.cloneID,
            configuration.showInFinderID,
            configuration.moveToTrashID,
        ].compactMap { $0 }
    }

    /// The items in default-layout order, less the palette-only ones, with
    /// fixed spaces between the glass capsule clusters.
    ///
    /// Adjacent bordered items share one glass background and a fixed space
    /// separates them ([Adopting Liquid Glass](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass)),
    /// so the spaces choose the groupings. An `NSToolbarItemGroup` always gets
    /// its own platter (measured on macOS 27.0 26A428), so the lifecycle group
    /// needs no space.
    var defaultItemIdentifiers: [NSToolbarItem.Identifier] {
        let clusterStarts = clusterStartIdentifiers
        let paletteOnly = Set(
            [
                configuration.stopAnywayID, configuration.restartAnywayID, configuration.cloneID,
                configuration.showInFinderID, configuration.moveToTrashID,
            ].compactMap { $0 })
        return itemIdentifiers.filter { !paletteOnly.contains($0) }.flatMap {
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
    private let preferences: AppPreferences
    private let instanceProvider: () -> VMInstance?
    /// The command each item but the lifecycle group and Transfers stands for.
    private let commandsByIdentifier: [NSToolbarItem.Identifier: VMCommand]
    /// What each of those items targets, held here because an item's target is
    /// weak — one per identifier for the manager's life, since AppKit makes an
    /// identifier's item again (the customization palette makes one beside the
    /// item in the toolbar) and every copy has to keep its target.
    private let targetsByIdentifier: [NSToolbarItem.Identifier: CommandTarget]

    /// The commands of the lifecycle group's segments, in segment order.
    private static let lifecycleCommands: [VMCommand] = [.startOrResume, .pause, .stop, .restart]

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "VMToolbarManager")

    // MARK: - Transfers state

    /// The VM whose transfer report the Transfers item and its popover show; weak so it never keeps an instance
    /// alive, and identity-compared to re-arm the observation only on a real selection swap.
    private weak var transfersInstance: VMInstance?
    /// The window whose toolbar holds the Transfers item, which its popover is shown in.
    private weak var transfersWindow: NSWindow?
    private var transfersObservation: ObservationLoop?
    /// The look the Transfers item was last given, `nil` while what it shows is unknown; a look equal to it
    /// redraws nothing, any other is applied whole.
    private var transfersLook: TransfersLook?
    private let transfersPopover = PopoverPresenter()
    /// The popover's content while it is up; let go when it closes.
    private var transfersContent: VMTransfersViewController?

    private static let transfersLabel = "Transfers"
    private static let transfersSymbol = "arrow.up.arrow.down"
    private static let noTransfersToolTip = "No transfers"

    /// Performs one command on its window's VM, whatever sends the item's
    /// action — the item itself or its overflow menu entry.
    private final class CommandTarget: NSObject {
        private let command: VMCommand
        private let instanceProvider: () -> VMInstance?

        init(command: VMCommand, instanceProvider: @escaping () -> VMInstance?) {
            self.command = command
            self.instanceProvider = instanceProvider
        }

        @MainActor @objc func runCommand(_ sender: Any?) {
            guard let instance = instanceProvider() else { return }
            VMCommandInvocation(command, .vm(instance)).send()
        }
    }

    // MARK: - Init

    init(
        configuration: Configuration,
        capabilities: VMCapabilityCatalog,
        preferences: AppPreferences,
        instanceProvider: @escaping () -> VMInstance?
    ) {
        self.configuration = configuration
        self.capabilities = capabilities
        self.preferences = preferences
        self.instanceProvider = instanceProvider
        let commands: [(NSToolbarItem.Identifier?, VMCommand)] = [
            (configuration.stopAnywayID, .stopAnyway),
            (configuration.restartAnywayID, .restartAnyway),
            (configuration.saveStateID, .suspend),
            (configuration.takeSnapshotID, .takeSnapshot),
            (configuration.copyToMacID, .copyGuestClipboardToMac),
            (configuration.copyToGuestID, .copyMacClipboardToGuest),
            (configuration.popOutID, .togglePopOut),
            (configuration.fullscreenID, .toggleFullscreen),
            (configuration.settingsToggleID, .toggleSettingsPane),
            (configuration.cloneID, .clone),
            (configuration.showInFinderID, .showInFinder),
            (configuration.moveToTrashID, .moveToTrash),
        ]
        let commandsByIdentifier = Dictionary(
            uniqueKeysWithValues: commands.compactMap { identifier, command in identifier.map { ($0, command) } })
        self.commandsByIdentifier = commandsByIdentifier
        self.targetsByIdentifier = commandsByIdentifier.mapValues {
            CommandTarget(command: $0, instanceProvider: instanceProvider)
        }
        super.init()
        transfersPopover.onClose = { [weak self] in
            guard let self, !self.transfersPopover.isShown else { return }
            self.transfersContent = nil
        }
    }

    // MARK: - Presentations

    /// How `command` presents on this manager's surface for `instance`.
    private func presentation(of command: VMCommand, on instance: VMInstance?) -> VMCommandPresentation? {
        command.presentation(
            on: instance, surface: configuration.surface, capabilities: capabilities, preferences: preferences)
    }

    private func image(for presentation: VMCommandPresentation) -> NSImage? {
        guard let symbol = presentation.symbol else {
            assertionFailure("\(presentation.title) presents no symbol on a toolbar")
            return nil
        }
        return .systemSymbol(symbol, accessibilityDescription: presentation.title)
    }

    // MARK: - Item Factory

    /// Creates the `NSToolbarItem` for the given identifier, or returns `nil` if it is not
    /// an item managed by this manager.
    func makeToolbarItem(for identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        switch identifier {
        case configuration.lifecycleID:
            return makeLifecycleGroup(identifier)

        case configuration.transfersID:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = Self.transfersLabel
            item.paletteLabel = Self.transfersLabel
            item.image = .systemSymbol(Self.transfersSymbol, accessibilityDescription: Self.transfersLabel)
            item.action = #selector(transfersTapped(_:))
            item.target = self
            item.toolTip = Self.noTransfersToolTip
            item.isBordered = true
            // Autovalidation fights the update methods' writes visibly here: the
            // items flicker when switching between stopped VMs.
            item.autovalidates = false
            // Enabled by the first update pass, which reads the VM's report.
            item.isEnabled = false
            return item

        default:
            guard let command = commandsByIdentifier[identifier] else { return nil }
            return makeCommandItem(identifier, command)
        }
    }

    /// The group whose segments are the lifecycle commands.
    private func makeLifecycleGroup(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItemGroup? {
        let presentations = Self.lifecycleCommands.compactMap { presentation(of: $0, on: nil) }
        guard presentations.count == Self.lifecycleCommands.count else {
            assertionFailure("The lifecycle commands are not all offered on \(configuration.surface)")
            return nil
        }
        let group = NSToolbarItemGroup(
            itemIdentifier: identifier,
            images: presentations.compactMap { image(for: $0) },
            selectionMode: .momentary,
            labels: presentations.map(\.title),
            target: self,
            action: #selector(lifecycleAction(_:))
        )
        group.label = "State Controls"
        // AppKit's collapsed form of a momentary group is a pull-down with no title, image, tooltip or
        // accessibility label, and `.automatic` switches to it before any item reaches the overflow menu
        // (measured on macOS 27.2.1 26B131).
        group.controlRepresentation = .expanded
        for (segment, presentation) in zip(group.subitems, presentations) {
            segment.toolTip = presentation.toolTip
        }
        group.autovalidates = false
        return group
    }

    /// The bordered image-backed item for `command` — the standard single-button
    /// shape, which merges into a shared glass capsule with adjacent bordered
    /// items.
    private func makeCommandItem(_ identifier: NSToolbarItem.Identifier, _ command: VMCommand) -> NSToolbarItem? {
        guard let presentation = presentation(of: command, on: nil), let target = targetsByIdentifier[identifier]
        else {
            assertionFailure("\(command) is offered on no \(configuration.surface) item")
            return nil
        }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = presentation.title
        item.paletteLabel = presentation.paletteLabel
        item.image = image(for: presentation)
        item.toolTip = presentation.toolTip
        item.target = target
        item.action = #selector(CommandTarget.runCommand(_:))
        item.isBordered = true
        // Autovalidation fights the update methods' writes visibly here: the
        // items flicker when switching between stopped VMs.
        item.autovalidates = false
        item.isEnabled = presentation.isEnabled
        return item
    }

    // MARK: - Toolbar State Updates

    /// Reads every presentation ``updateToolbarItems(in:)`` applies, for a host
    /// to call inside its observation `track:` closure.
    ///
    /// Reading the presentations themselves keeps the read set in step with the
    /// state they apply; Transfers observes its own report.
    func trackItemState() {
        let instance = instanceProvider()
        for command in Self.lifecycleCommands + Array(commandsByIdentifier.values) {
            _ = presentation(of: command, on: instance)
        }
    }

    /// Applies VM state to the items of `window`'s toolbar.
    ///
    /// An item missing from the toolbar is a silent skip — the user may have
    /// removed it via customization.
    func updateToolbarItems(in window: NSWindow) {
        guard let toolbar = window.toolbar else {
            Self.logger.log(.warning, "updateToolbarItems: the window has no toolbar — toolbar state will be stale")
            return
        }
        let instance = instanceProvider()
        if instance == nil {
            Self.logger.log(.debug, "updateToolbarItems: no instance available")
        }
        for item in toolbar.items {
            if item.itemIdentifier == configuration.lifecycleID {
                updateLifecycleGroup(item, instance: instance)
            } else if let command = commandsByIdentifier[item.itemIdentifier],
                let presentation = presentation(of: command, on: instance)
            {
                apply(presentation, to: item)
            }
        }
        updateTransfersItem(in: window, instance: instance)
    }

    /// Shows `presentation` on `item`, reassigning only what differs so no-op
    /// updates don't trigger an AppKit redraw.
    private func apply(_ presentation: VMCommandPresentation, to item: NSToolbarItem) {
        item.isEnabled = presentation.isEnabled
        if item.label != presentation.title {
            item.label = presentation.title
            item.image = image(for: presentation)
        }
        if item.toolTip != presentation.toolTip { item.toolTip = presentation.toolTip }
    }

    private func updateLifecycleGroup(_ item: NSToolbarItem, instance: VMInstance?) {
        guard let group = item as? NSToolbarItemGroup, group.subitems.count == Self.lifecycleCommands.count else {
            Self.logger.log(.warning, "updateLifecycleGroup: lifecycle group malformed — wrong type or subitem count")
            return
        }
        for (segment, command) in zip(group.subitems, Self.lifecycleCommands) {
            guard let presentation = presentation(of: command, on: instance) else { continue }
            apply(presentation, to: segment)
        }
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
        guard look != transfersLook else { return }
        transfersLook = look
        let glyph = NSImage.systemSymbol(Self.transfersSymbol, accessibilityDescription: Self.transfersLabel)
        item.image = look.ring.map { glyph.withProgressRing(fraction: $0) } ?? glyph
        item.isEnabled = look.isEnabled
        if item.toolTip != look.toolTip { item.toolTip = look.toolTip }
        item.badge = look.marksRefusal ? .text("!") : nil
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
    // MARK: - Actions

    @objc private func lifecycleAction(_ group: NSToolbarItemGroup) {
        guard Self.lifecycleCommands.indices.contains(group.selectedIndex) else {
            Self.logger.log(
                .warning,
                "lifecycleAction: unexpected selectedIndex \(group.selectedIndex, privacy: .public)")
            return
        }
        guard let instance = instanceProvider() else { return }
        VMCommandInvocation(Self.lifecycleCommands[group.selectedIndex], .vm(instance)).send()
    }
}
