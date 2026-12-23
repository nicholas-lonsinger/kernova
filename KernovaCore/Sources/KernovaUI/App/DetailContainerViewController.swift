import Cocoa
import KernovaCommandModel
import KernovaCore
import KernovaLogging
import KernovaVirtualization

/// AppKit container that layers pure-AppKit VM displays on top of the detail
/// content (the empty state, or the per-VM detail router).
///
/// Each running VM that displays inline gets its own `VMDisplayBackingView` (and
/// thus its own `VZVirtualMachineView`). Switching VMs swaps visibility rather
/// than reassigning the `virtualMachine` property, which `VZVirtualMachineView`
/// does not handle correctly. The detail content layer stays in the view
/// hierarchy at all times beneath the backing views.
@MainActor
final class DetailContainerViewController: NSViewController {
    private let viewModel: VMLibraryViewModel
    private var backingViews: [UUID: VMDisplayBackingView] = [:]
    private var activeBackingViewID: UUID?
    private var stateObservation: ObservationLoop?

    /// The VM whose inline guest display should take keyboard focus when it
    /// appears, set at the moment of a user start, resume, or pop-in.
    ///
    /// The request is expired rather than fulfilled as soon as the user is
    /// looking at or typing in something else, so the display never yanks
    /// focus later than the action that requested it.
    private var armedGuestFocusID: UUID?

    // MARK: - Detail content layer

    private let contentContainer = NSView()
    private lazy var emptyStateView = DetailEmptyStateView.noSelection { [weak self] in
        self?.presentCreationWizard()
    }
    /// What a selected bundle Kernova can't read shows.
    private lazy var unreadableStateView = DetailEmptyStateView.unreadable { [weak self] in
        self?.viewModel.showConfigCheck()
    }
    /// Shown until the library's first listing lands — a bare pane, because
    /// at that point the app knows of no VM to show and cannot yet say there
    /// is none.
    private let unloadedLibraryView = NSView()
    private var routerVC: VMDetailRouterViewController?
    /// What a selected arrival, or a selected bundle whose read has not
    /// landed, shows: a label under a spinner, until it becomes the VM the
    /// router takes over.
    private var arrivalPlaceholderVC: DetailStatusPlaceholderViewController?
    private var currentContentView: NSView?
    private var displayedInstanceID: UUID?

    /// Drives the AppKit creation-wizard sheet.
    private let wizardPresenter = SheetPresenter()
    /// Set when a wizard presentation is requested before the window exists;
    /// `viewDidAppear` honors it once the window is available.
    private var pendingWizard = false

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "DetailContainerVC")

    // MARK: - Init

    init(viewModel: VMLibraryViewModel) {
        self.viewModel = viewModel
        super.init(nibName: nil, bundle: nil)
        viewModel.libraryWindowPresenter = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - View Lifecycle

    override func loadView() {
        let container = NSView()
        container.wantsLayer = true

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(contentContainer)
        NSLayoutConstraint.activate([
            contentContainer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            // Pin the top to the safe area so detail content clears the
            // full-size-content window's toolbar.
            contentContainer.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
        ])

        self.view = container
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        updateContent()
        updateDisplayState()
        if stateObservation == nil { observeState() }
        if pendingWizard { presentCreationWizard() }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stateObservation?.cancel()
        stateObservation = nil
        if wizardPresenter.isShown { wizardPresenter.close() }
        for id in Array(backingViews.keys) {
            removeBackingView(for: id)
        }
        armedGuestFocusID = nil
    }

    // MARK: - Detail content (empty state ⇆ router)

    private func updateContent() {
        // "No Virtual Machine Selected", with its New Virtual Machine button, is
        // a claim about the library — wrong, and actionable, while the library is
        // still being listed.
        guard viewModel.hasLoadedLibrary else {
            displayedInstanceID = nil
            showContentView(unloadedLibraryView)
            return
        }
        if case .arriving(let arrival)? = viewModel.selectedEntry {
            showStatusPlaceholder(label: arrival.statePresentation.text)
            return
        }
        if case .pending? = viewModel.selectedEntry {
            showStatusPlaceholder(label: PendingBundle.statusText)
            return
        }
        if case .pendingImport? = viewModel.selectedEntry {
            showStatusPlaceholder(label: PendingImport.statusText)
            return
        }
        if case .unreadable(let bundle)? = viewModel.selectedEntry {
            displayedInstanceID = nil
            unreadableStateView.setTitle("Kernova can\u{2019}t read \u{201C}\(bundle.name)\u{201D}")
            showContentView(unreadableStateView)
            return
        }
        if let selected = viewModel.selectedInstance {
            let router: VMDetailRouterViewController
            if let existing = routerVC {
                router = existing
            } else {
                router = VMDetailRouterViewController(instance: selected, viewModel: viewModel)
                addChild(router)
                routerVC = router
            }
            if displayedInstanceID != selected.id {
                displayedInstanceID = selected.id
                router.reconfigure(instance: selected, viewModel: viewModel)
            }
            showContentView(router.view)
        } else {
            displayedInstanceID = nil
            showContentView(emptyStateView)
        }
    }

    /// Shows `label` under a spinner, for a selected row on its way to
    /// becoming a VM: an arrival, or a bundle whose read has not landed.
    private func showStatusPlaceholder(label: String) {
        displayedInstanceID = nil
        let placeholder: DetailStatusPlaceholderViewController
        if let existing = arrivalPlaceholderVC {
            placeholder = existing
        } else {
            placeholder = DetailStatusPlaceholderViewController()
            addChild(placeholder)
            arrivalPlaceholderVC = placeholder
        }
        placeholder.configure(label: label)
        showContentView(placeholder.view)
    }

    private func showContentView(_ newView: NSView) {
        guard currentContentView !== newView else { return }
        currentContentView?.removeFromSuperview()
        contentContainer.addFullSizeSubview(newView)
        currentContentView = newView
    }

    // MARK: - Backing View Management

    private func backingView(for instance: VMInstance) -> VMDisplayBackingView {
        if let existing = backingViews[instance.id] {
            return existing
        }

        let backing = VMDisplayBackingView()
        backing.isHidden = true
        let instanceID = instance.id
        backing.onResume = { [weak viewModel] in
            guard let viewModel,
                let target = viewModel.instances.first(where: { $0.id == instanceID })
            else { return }
            Task { await viewModel.resume(target) }
        }
        backing.transferHost = { [weak viewModel] in
            viewModel?.instances.first(where: { $0.id == instanceID })
        }
        backing.onDisplayFollowsView = { [weak viewModel] backingScale in
            viewModel?.instances.first(where: { $0.id == instanceID })?.displayFollowsView(at: backingScale)
        }

        backing.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(backing)
        NSLayoutConstraint.activate([
            backing.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backing.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backing.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            backing.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        backingViews[instance.id] = backing
        return backing
    }

    private func removeBackingView(for id: UUID) {
        guard let backing = backingViews.removeValue(forKey: id) else { return }
        backing.detach()
        backing.removeFromSuperview()
        if activeBackingViewID == id {
            activeBackingViewID = nil
        }
    }

    // MARK: - Display Boot Geometry

    /// The area an inline display will fill, or `nil` while the pane has no
    /// window or has not been laid out yet.
    ///
    /// Measures `contentContainer`, which carries the same top-safe-area
    /// constraints a backing view gets.
    func displayBootSurface() -> DisplayBootSurface? {
        guard let window = view.window else { return nil }
        let size = contentContainer.bounds.size
        guard size.width > 0, size.height > 0 else { return nil }
        return DisplayBootSurface(pointSize: size, backingScaleFactor: window.backingScaleFactor)
    }

    // MARK: - State Observation

    private func observeState() {
        stateObservation = observeRecurring(
            track: { [weak self] in
                guard let self else { return }
                // Load completion is its own signal: a library that reads back
                // empty changes nothing else, so without this the pane would
                // never leave `unloadedLibraryView`.
                _ = self.viewModel.hasLoadedLibrary
                _ = self.viewModel.selectedInstance
                // A selected arrival's label follows its stage (Cancelling).
                _ = self.viewModel.selectedEntry?.arrival?.statePresentation
                _ = self.viewModel.selectedInstance?.displayOverlays
                _ = self.viewModel.selectedInstance?.displayMode
                _ = self.viewModel.selectedInstance?.detailPaneMode
                _ = self.viewModel.selectedInstance?.hasLiveVirtualMachine
                _ = self.viewModel.selectedInstance?.hasActiveDisplay
                _ = self.viewModel.selectedInstance?.processEndInstruction
                // Everything `displayViewSettings` reads, so a settings change —
                // and a fullscreen transition, which moves what system-key
                // forwarding resolves to — reaches the live view.
                _ = self.viewModel.selectedInstance?.displayViewSettings
                // Track instances with backing views so a stop or a move out of
                // inline mode is detected, and the array itself for adds/removes.
                _ = self.viewModel.instances.count
                for id in self.backingViews.keys {
                    if let inst = self.viewModel.instances.first(where: { $0.id == id }) {
                        _ = inst.displayOverlays
                        _ = inst.hasLiveVirtualMachine
                        _ = inst.hasActiveDisplay
                        _ = inst.displayMode
                        _ = inst.displayViewSettings
                    }
                }
            },
            apply: { [weak self] in
                self?.updateContent()
                self?.updateDisplayState()
            }
        )
    }

    private func updateDisplayState() {
        // A pending focus request survives only while its VM stays selected:
        // switching VMs mid-boot is user interaction, and fulfilling on a later
        // re-select would be the late focus steal this exists to prevent.
        if let armedID = armedGuestFocusID, armedID != viewModel.selectedInstance?.id {
            armedGuestFocusID = nil
        }

        // Ahead of the early return below: a hidden backing view stays attached and
        // constrained, so a VM whose Settings pane is up still reconfigures its
        // guest on every window resize unless the settings reach it here.
        for (id, backing) in backingViews {
            guard let instance = viewModel.instances.first(where: { $0.id == id }) else { continue }
            backing.apply(instance.displayViewSettings)
        }

        // Evict backing views for VMs no longer running inline
        let activeInlineIDs = Set(
            viewModel.instances
                .filter {
                    $0.hasLiveVirtualMachine && $0.displayMode == .inline
                        && $0.hasActiveDisplay
                }
                .map(\.id)
        )
        let staleIDs = backingViews.keys.filter { !activeInlineIDs.contains($0) }
        for id in staleIDs {
            removeBackingView(for: id)
            Self.logger.log(.debug, "Removed stale backing view for VM \(id)")
        }

        guard let instance = viewModel.selectedInstance,
            let display = instance.session?.virtualMachineSession?.displayHandle,
            instance.displayMode == .inline,
            instance.hasActiveDisplay,
            instance.detailPaneMode == .display
        else {
            // The armed VM's display is presentable but the user is looking
            // elsewhere (Settings pane, popped out): the hand-off moment has
            // passed, so expire the request instead of letting it fire on a
            // later pane switch.
            if let selected = viewModel.selectedInstance, armedGuestFocusID == selected.id,
                selected.hasLiveVirtualMachine, selected.hasActiveDisplay
            {
                armedGuestFocusID = nil
            }
            if let currentID = activeBackingViewID, let current = backingViews[currentID] {
                current.isHidden = true
                Self.logger.log(.debug, "VM display hidden — detail content visible")
            }
            activeBackingViewID = nil
            return
        }

        if let currentID = activeBackingViewID, currentID != instance.id,
            let current = backingViews[currentID]
        {
            current.isHidden = true
        }

        let backing = backingView(for: instance)
        if backing.isHidden {
            backing.isHidden = false
            Self.logger.log(.debug, "VM display shown for '\(instance.name, privacy: .public)'")
        }
        activeBackingViewID = instance.id

        let overlays = instance.displayOverlays
        backing.update(
            display: display,
            isPaused: overlays.isPaused,
            transitionText: overlays.transitionText,
            processEnd: instance.processEndInstruction,
            settings: instance.displayViewSettings
        )

        if armedGuestFocusID == instance.id {
            armedGuestFocusID = nil
            // A first responder inside a text-editing session means the user
            // started typing somewhere since the request — leave them be.
            if let window = view.window, !(window.firstResponder is NSText) {
                window.makeFirstResponder(backing.machineView)
            }
        }
    }
}

// MARK: - Creation wizard

extension DetailContainerViewController {
    private func createVM(
        from creationVM: VMCreationViewModel,
        presentingFailureOn vc: VMCreationWizardViewController
    ) {
        // The create registers its row and returns, so the only failure that
        // can reach here is the refusal raised before anything was written —
        // presented on the wizard's own sheet, which still holds the library
        // window: an alert routed there would wait for the wizard to close.
        do {
            try viewModel.createVM(from: creationVM)
            wizardPresenter.close()
        } catch {
            vc.presentCreationFailure(
                message: (error as? CommandError)?.message(in: .app) ?? error.localizedDescription)
        }
    }
}

// MARK: - LibraryWindowPresenting

extension DetailContainerViewController: LibraryWindowPresenting {
    func focusGuestDisplay(for instance: VMInstance) {
        guard let window = view.window else { return }
        if let backing = backingViews[instance.id], !backing.isHidden {
            window.makeFirstResponder(backing.machineView)
        } else {
            armedGuestFocusID = instance.id
        }
    }

    func presentCreationWizard() {
        guard !wizardPresenter.isShown else { return }
        guard let window = view.window else {
            pendingWizard = true
            return
        }
        pendingWizard = false
        let creationVM = viewModel.makeCreationViewModel()
        // Started with the wizard rather than on the restore image step, which
        // cannot be left on "Download Latest" until the lookup answers.
        creationVM.loadLatestImageDetails()
        let wizard = VMCreationWizardViewController(creationVM: creationVM)
        wizard.onCancel = { [weak self] in self?.wizardPresenter.close() }
        wizard.onCreate = { [weak self, weak wizard] creationVM in
            guard let self, let wizard else { return }
            createVM(from: creationVM, presentingFailureOn: wizard)
        }
        wizardPresenter.show(content: wizard, in: window)
        Self.logger.log(.notice, "Presented creation wizard")
    }
}
