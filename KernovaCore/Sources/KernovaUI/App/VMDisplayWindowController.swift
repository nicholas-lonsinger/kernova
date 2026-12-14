import Cocoa
import KernovaCore
import KernovaLogging
import KernovaVirtualization

/// A dedicated window displaying a single VM's screen, either as a resizable
/// pop-out window or in native macOS fullscreen.
///
/// A view under ``VMDisplayPlacementController``: it reports the transitions
/// AppKit performs and writes neither placement field itself.
@MainActor
final class VMDisplayWindowController: NSWindowController, NSWindowDelegate {
    /// What the window observed about itself as it closed, sampled while the
    /// close is still dispatching.
    struct CloseContext {
        /// The display the window was on, which a fullscreen window has already
        /// left by the time its close is handled.
        let lastDisplayID: CGDirectDisplayID?
    }

    let instance: VMInstance
    /// Reports a fullscreen enter/exit AppKit performed.
    var onEnteredFullscreen: (() -> Void)?
    var onExitedFullscreen: (() -> Void)?
    /// Reports the close, while the window is still dispatching it.
    var onWillClose: ((CloseContext) -> Void)?
    /// Asks the owner to dismiss this window: the VM went away out from under
    /// it. Fires on every observation tick while that holds.
    var onRequestDismissal: (() -> Void)?
    private var lastDisplayID: CGDirectDisplayID?
    /// Whether a close is in flight, so the fullscreen transitions AppKit runs
    /// as part of closing the window are not reported as placement changes —
    /// only the view can tell those from a user-initiated enter or exit.
    private var isClosing = false
    private let toolbarManager: VMToolbarManager
    private let backingView: VMDisplayBackingView
    private let transferBanner: VMDisplayTransferBanner
    private var instanceObservation: ObservationLoop?

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "VMDisplayWindowController")

    init(
        instance: VMInstance, capabilities: VMCapabilityCatalog, preferences: AppPreferences,
        stage: WindowStage, onResume: @escaping () -> Void
    ) {
        self.instance = instance
        self.toolbarManager = VMToolbarManager(
            configuration: .init(
                lifecycleID: NSToolbarItem.Identifier("displayLifecycle"),
                stopAnywayID: NSToolbarItem.Identifier("displayStopAnyway"),
                restartAnywayID: NSToolbarItem.Identifier("displayRestartAnyway"),
                saveStateID: NSToolbarItem.Identifier("displaySaveState"),
                takeSnapshotID: NSToolbarItem.Identifier("displayTakeSnapshot"),
                copyToMacID: NSToolbarItem.Identifier("displayCopyToMac"),
                copyToGuestID: NSToolbarItem.Identifier("displayCopyToGuest"),
                transfersID: NSToolbarItem.Identifier("displayTransfers"),
                popOutID: NSToolbarItem.Identifier("displayPopOut"),
                fullscreenID: NSToolbarItem.Identifier("displayFullscreen"),
                settingsToggleID: nil,
                cloneID: nil,
                showInFinderID: nil,
                moveToTrashID: nil,
                surface: .displayWindowToolbar
            ),
            capabilities: capabilities,
            preferences: preferences,
            instanceProvider: { [weak instance] in instance }
        )

        let backing = VMDisplayBackingView()
        backing.onResume = onResume
        backing.transferHost = { [weak instance] in instance }
        let overlays = instance.displayOverlays
        backing.update(
            display: instance.session?.virtualMachineSession?.displayHandle,
            isPaused: overlays.isPaused,
            transitionText: overlays.transitionText,
            processEnd: instance.processEndInstruction,
            settings: instance.displayViewSettings
        )
        self.backingView = backing
        self.transferBanner = VMDisplayTransferBanner(instance: instance, over: backing)

        let window = stage.makeWindow(
            NSRect(x: 0, y: 0, width: 1280, height: 800), [.titled, .closable, .miniaturizable, .resizable])
        window.contentView = backing
        window.minSize = NSSize(width: 640, height: 400)
        window.collectionBehavior = [.fullScreenPrimary]

        super.init(window: window)
        window.delegate = self
        windowFrameAutosaveName = stage.autosave.displayFrame(for: instance.instanceID)

        let toolbar = NSToolbar(identifier: stage.autosave.displayToolbar)
        toolbar.delegate = self
        // The autosaved configuration is restored when the toolbar is attached to
        // the window, so every property must be set before the attach below.
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = stage.autosave.savesState
        window.toolbar = toolbar
        window.toolbarStyle = .unified

        updateWindowTitle()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Lifecycle

    /// Readies the window to go on screen — with the keyboard in the guest
    /// when it goes up in front — and starts following the VM.
    func prepareToShow(front: Bool) {
        // Re-derived here rather than trusted from `init`: the placement
        // controller writes `displayMode` between constructing this controller
        // and showing it, so a VM opening straight into fullscreen resolves
        // `.fullscreenOnly` against the mode it is actually in — and it lands
        // before the machine view takes focus below, which is when system-key
        // capture starts to matter.
        backingView.apply(instance.displayViewSettings)
        if front {
            window?.makeFirstResponder(backingView.machineView)
        }
        updateToolbarItems()
        observeInstance()
    }

    /// Closes the window on the owner's behalf; idempotent.
    ///
    /// The display is sampled here because a fullscreen window has left its
    /// screen by the time `windowWillClose(_:)` runs.
    func closeFromOwner() {
        guard !isClosing else { return }
        isClosing = true
        lastDisplayID = window?.screen?.displayID
        window?.close()
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        isClosing = true
        if lastDisplayID == nil {
            lastDisplayID = window?.screen?.displayID
        }
        instanceObservation?.cancel()
        instanceObservation = nil
        transferBanner.stop()
        onWillClose?(CloseContext(lastDisplayID: lastDisplayID))
    }

    func window(
        _ window: NSWindow,
        willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        // Toggling `toolbar?.isVisible` on fullscreen enter/exit writes into the
        // autosaved toolbar configuration (quitting while fullscreen persists
        // "hidden"); `.autoHideToolbar` hides it without that write, sliding it in
        // with the menu bar on hover. It requires `.autoHideMenuBar`, which
        // requires `.autoHideDock`.
        [.fullScreen, .autoHideMenuBar, .autoHideDock, .autoHideToolbar]
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        transferBanner.setFullScreen(true)
        guard !isClosing else { return }
        onEnteredFullscreen?()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        transferBanner.setFullScreen(false)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard !isClosing else { return }
        onExitedFullscreen?()
    }

    // MARK: - Instance Observation

    private func observeInstance() {
        instanceObservation = observeRecurring(
            track: { [weak self] in
                guard let self else { return }
                // Everything the toolbar's items read, owned by the manager so
                // the read set stays in step with the enablement it feeds —
                // the lifecycle among them.
                self.toolbarManager.trackItemState()
                _ = self.instance.lifecycle.hasSessionToShow
                // Everything `displayViewSettings` reads, so a settings change —
                // and a fullscreen transition, which moves what system-key
                // forwarding resolves to — reaches the live view.
                _ = self.instance.displayViewSettings
                _ = self.instance.displayOverlays
                _ = self.instance.hasLiveEphemeralSession
                _ = self.instance.name
                _ = self.instance.processEndInstruction
            },
            apply: { [weak self] in
                guard let self else { return }
                if !self.instance.lifecycle.hasSessionToShow {
                    // The session whose display the window shows is gone, and
                    // nothing is bringing one up.
                    self.onRequestDismissal?()
                } else {
                    let overlays = self.instance.displayOverlays
                    self.backingView.update(
                        display: self.instance.session?.virtualMachineSession?.displayHandle,
                        isPaused: overlays.isPaused,
                        transitionText: overlays.transitionText,
                        processEnd: self.instance.processEndInstruction,
                        settings: self.instance.displayViewSettings
                    )
                    self.updateToolbarItems()
                    self.updateWindowTitle()
                }
            }
        )
    }

    // MARK: - Toolbar State

    private func updateToolbarItems() {
        guard let window else {
            Self.logger.log(.warning, "updateToolbarItems: window is nil — toolbar state will be stale")
            return
        }
        toolbarManager.updateToolbarItems(in: window)
    }

    private func updateWindowTitle() {
        let name = EphemeralModeCopy.titleName(
            instance.name, ephemeralSessionRunning: instance.hasLiveEphemeralSession)
        window?.title = "\(name) — Display"
    }
}

// MARK: - NSToolbarDelegate

extension VMDisplayWindowController: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace] + toolbarManager.defaultItemIdentifiers
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.space, .flexibleSpace] + toolbarManager.itemIdentifiers
    }

    func toolbarWillAddItem(_ notification: Notification) {
        // A palette-added item is born with factory-default labels and enablement,
        // and during will-add it is not yet in `toolbar.items` — refresh one
        // runloop turn later so it reflects VM state.
        Task { @MainActor [weak self] in
            self?.updateToolbarItems()
        }
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        toolbarManager.makeToolbarItem(for: itemIdentifier)
    }
}

// MARK: - NSScreen Display ID

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
