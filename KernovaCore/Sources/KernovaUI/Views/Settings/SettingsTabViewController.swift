import AppKit
import KernovaCore
import KernovaLogging

/// A Settings pane that can outgrow the window and shows a scroller flash to
/// say there is more below.
///
/// The flash latches after firing once, so a pane that lives as long as the
/// Settings window would cue only its first visit. The tab container re-arms
/// every pane it selects, which is what makes the cue greet each arrival.
@MainActor
protocol SettingsPaneScrollCueing: AnyObject {
    /// Re-arms the pane's "more below" flash for a fresh appearance.
    func rearmScrollMoreCue()
}

/// A Settings pane: brings what it shows up to date and publishes its size
/// through `publishSettingsPaneSize`.
///
/// The tab container calls it for the pane it is about to show — before the
/// window orders in, and on every tab switch — so the window has the pane's
/// height before AppKit fits the window onto its screen.
@MainActor
protocol SettingsPaneContent: NSViewController {
    func refreshContent()
}

/// A Settings pane that renders what it shows from observable state: while the
/// pane is on screen it runs ``renderObserved()`` under observation, so
/// whatever the render reads is what re-renders it — nothing lists the reads
/// by hand, and a write from any surface reaches the pane.
@MainActor
class SettingsPaneViewController: NSViewController, SettingsPaneContent {
    private var rendering: ObservationLoop?

    /// Sets every control from current state and publishes the pane's size.
    func refreshContent() {}

    /// What runs under observation while the pane is on screen: the whole
    /// render, which is ``refreshContent()`` unless the pane re-renders more
    /// than it first shows.
    func renderObserved() {
        refreshContent()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        rendering?.cancel()
        rendering = observeRendering { [weak self] in self?.renderObserved() }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        rendering?.cancel()
        rendering = nil
    }
}

/// A Settings pane's root view: `content`, pinned to every edge.
///
/// The pane is measured through `content`, never the root: AppKit holds a
/// view controller's view to its `preferredContentSize` with a priority-501
/// `NSViewController.preferredContentSize.height` constraint, which outranks
/// the fitting compression, so the root's own `fittingSize` never drops below
/// the size last published.
@MainActor
final class SettingsPaneRootView: NSView {
    let content: NSView

    init(content: NSView) {
        self.content = content
        super.init(frame: .zero)
        // The size flows from the content. With autoresizing-mask constraints,
        // NSTabViewController frames the pane to the tab view's bounds, which
        // collide with the content's explicit width (the logged "Conflicting
        // constraints" warning) and stretch the content to the tab view's height.
        translatesAutoresizingMaskIntoConstraints = false
        addFullSizeSubview(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SettingsPaneRootView does not support NSCoder")
    }
}

extension NSViewController {
    /// Measures this Settings pane at ``SettingsPaneMetrics/width`` and
    /// publishes the result as `preferredContentSize`, which
    /// `SettingsTabViewController` resizes the window to whenever it changes.
    ///
    /// The pane's view is a ``SettingsPaneRootView``. A pane calls this from
    /// ``SettingsPaneContent/refreshContent()`` and after anything that changes
    /// what it shows, such as a note appearing. A wrapping caption's height stays single-line until a
    /// layout pass resolves its wrap width, so a pane not yet in a window is
    /// laid out at the pane width, `layoutHeight` tall, before it is measured.
    func publishSettingsPaneSize(layoutHeight: CGFloat = SettingsPaneMetrics.width) {
        guard let root = view as? SettingsPaneRootView else {
            assertionFailure("A Settings pane's view is a SettingsPaneRootView")
            return
        }
        if root.window == nil {
            root.setFrameSize(NSSize(width: SettingsPaneMetrics.width, height: layoutHeight))
        }
        root.layoutSubtreeIfNeeded()
        let size = root.content.fittingSize
        guard size != preferredContentSize else { return }
        preferredContentSize = size
    }
}

/// Layout tokens shared by every pane of the Settings window.
///
/// Surface-specific, so they live here (next to the tab container that owns the
/// surface) rather than in the context-neutral `GroupedFormStyle`.
enum SettingsPaneMetrics {
    /// Fixed content width of every Settings pane.
    ///
    /// Each pane's root view pins to this explicitly instead of inheriting the
    /// tab view's bounds — see `SettingsTabViewController`'s sizing contract.
    static let width: CGFloat = 520

    /// The tallest a pane can be while `window` still fits `visibleFrame`
    /// below its top edge — the window grows downward from a fixed top — or
    /// the whole visible height while the window is on no screen.
    ///
    /// A pane taller than this scrolls; below it, the window follows the pane.
    @MainActor static func maxHeight(in window: NSWindow?, visibleFrame: NSRect) -> CGFloat {
        let chrome = window.map { $0.frame.height - $0.contentRect(forFrameRect: $0.frame).height } ?? 0
        let windowTop = window?.screen == nil ? nil : window?.frame.maxY
        return maxHeight(windowTop: windowTop, visibleFrame: visibleFrame, chrome: chrome)
    }

    /// `frame` moved up just enough that its bottom edge is inside
    /// `visibleFrame`, never so far that its top edge leaves it — where AppKit
    /// puts a window as it orders in.
    static func lifted(_ frame: NSRect, into visibleFrame: NSRect) -> NSRect {
        guard frame.minY < visibleFrame.minY else { return frame }
        var lifted = frame
        lifted.origin.y = min(visibleFrame.minY, visibleFrame.maxY - frame.height)
        return lifted
    }

    /// The pane height that keeps a window whose top edge sits at `windowTop`
    /// — or the top of `visibleFrame` when `nil` — inside `visibleFrame`.
    static func maxHeight(windowTop: CGFloat?, visibleFrame: NSRect, chrome: CGFloat) -> CGFloat {
        let top = min(windowTop ?? visibleFrame.maxY, visibleFrame.maxY)
        return top - visibleFrame.minY - chrome
    }
}

extension SettingsPane {
    /// Whether a build with `entitlements` has this pane: the Networks pane
    /// only where the build can create a named network.
    @MainActor func isOffered(by entitlements: EntitlementService) -> Bool {
        self != .networks || !NetworksSettingsViewController.creatableKinds(entitlements).isEmpty
    }
}

/// The toolbar-style tab container for the Settings window: one tab per
/// ``SettingsPane`` the build offers.
///
/// The Reminders, Clipboard, Keyboard, Networks and Tags panes need the app's
/// `VMLibraryViewModel`, so this controller is constructed with it.
@MainActor
final class SettingsTabViewController: NSTabViewController {
    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "SettingsTabViewController")

    private let viewModel: VMLibraryViewModel
    /// The visible frame the window must fit inside, which caps a pane's height.
    private let visibleFrame: @MainActor (_ window: NSWindow?) -> NSRect?

    init(viewModel: VMLibraryViewModel, visibleFrame: @escaping @MainActor (_ window: NSWindow?) -> NSRect?) {
        self.viewModel = viewModel
        self.visibleFrame = visibleFrame
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SettingsTabViewController does not support NSCoder")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tabStyle = .toolbar
        for pane in SettingsPane.allCases where pane.isOffered(by: viewModel.entitlements) {
            let item = NSTabViewItem(viewController: makeController(pane))
            item.identifier = pane.rawValue
            item.label = pane.label
            item.image = Self.symbol(pane.symbolName)
            addTabViewItem(item)
        }
    }

    private func makeController(_ pane: SettingsPane) -> any SettingsPaneContent {
        switch pane {
        case .general: GeneralSettingsViewController(viewModel: viewModel)
        case .reminders: RemindersSettingsViewController(viewModel: viewModel, visibleFrame: visibleFrame)
        case .clipboard: ClipboardSettingsViewController(viewModel: viewModel)
        case .keyboard: KeyboardSettingsViewController(viewModel: viewModel)
        case .networks: NetworksSettingsViewController(viewModel: viewModel)
        case .tags: TagsSettingsViewController(viewModel: viewModel)
        case .advanced:
            AdvancedSettingsViewController(
                preferences: viewModel.preferences,
                commandLineTool: viewModel.library.bundleProducts.commandLineTool)
        }
    }

    /// Selects the pane `destination` names and, for a network, its row.
    ///
    /// A pane this build does not offer leaves the selection where it is.
    func show(_ destination: SettingsDestination) {
        loadViewIfNeeded()
        let index = tabView.indexOfTabViewItem(withIdentifier: destination.pane.rawValue)
        guard index != NSNotFound else { return }
        selectedTabViewItemIndex = index
        if case .network(let id) = destination {
            (tabViewItems[index].viewController as? NetworksSettingsViewController)?.reveal(id)
        }
    }

    /// Resizes the window to fit the newly selected pane, System Settings-style.
    ///
    /// `NSTabViewController` does not do this itself: it sizes the window from
    /// the initial pane at `NSWindow(contentViewController:)` time and then
    /// keeps whatever height the window has, letting a shorter pane stretch and
    /// a taller pane clip. A later change is picked up by
    /// ``preferredContentSizeDidChange(for:)``.
    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        fitWindow(to: tabViewItem?.viewController)
        // After the resize, never before: the cue is a statement about the pane
        // overflowing the window it just got, and re-arming against the outgoing
        // tab's height would answer for the wrong geometry.
        rearmScrollMoreCue(on: tabViewItem?.viewController)
    }

    /// Brings the selected pane up to date and sizes the window to it, before
    /// the window orders in.
    ///
    /// AppKit fits a window onto its screen as it orders in, before any
    /// `viewWillAppear()`, so a window still at a stale height — the one
    /// `NSWindow(contentViewController:)` gave it, or a previous pane's — is
    /// moved by that fit when its saved top-left puts its bottom off screen.
    func prepareToShow() {
        loadViewIfNeeded()
        fitWindow(to: tabView.selectedTabViewItem?.viewController)
    }

    /// Resizes the window when the selected pane's content changes size while
    /// it is on screen — a note appearing or going away.
    override func preferredContentSizeDidChange(for viewController: NSViewController) {
        super.preferredContentSizeDidChange(for: viewController)
        guard viewController === tabView.selectedTabViewItem?.viewController else { return }
        resizeWindow(toFit: viewController)
    }

    /// Cues the pane the window opened on, once that window is on screen.
    ///
    /// Reopening the window re-shows the pane the last session left selected
    /// without a tab switch, so this is the only hook that cues it. It has to be
    /// `viewDidAppear`, not `viewWillAppear`: the scroller flash animates a
    /// fade-in, and one started before the window is ordered on screen is
    /// already spent by the time anyone can look — leaving the pane's first
    /// visit showing a scroller that only fades out, unlike every later visit.
    override func viewDidAppear() {
        super.viewDidAppear()
        rearmScrollMoreCue(on: tabView.selectedTabViewItem?.viewController)
    }

    /// Re-arms `pane`'s "more below" flash, for panes that publish one.
    private func rearmScrollMoreCue(on pane: NSViewController?) {
        (pane as? any SettingsPaneScrollCueing)?.rearmScrollMoreCue()
    }

    /// Brings `pane` up to date and resizes the window to the size it publishes.
    private func fitWindow(to pane: NSViewController?) {
        guard let pane = pane as? SettingsPaneContent else { return }
        pane.refreshContent()
        resizeWindow(toFit: pane)
    }

    /// Resizes the window so its content area matches `pane`'s
    /// `preferredContentSize`, animated only while the window is on screen.
    ///
    /// The top-left corner is kept anchored, matching the system apps' behavior,
    /// unless that leaves the bottom edge off screen: then the window moves up
    /// as AppKit moves it when it orders in.
    ///
    /// No-ops until the window exists and the pane has published a size.
    private func resizeWindow(toFit pane: NSViewController) {
        guard let window = view.window, pane.preferredContentSize != .zero else { return }
        let contentRect = NSRect(origin: .zero, size: pane.preferredContentSize)
        let targetSize = window.frameRect(forContentRect: contentRect).size
        var frame = window.frame
        frame.origin.y += frame.height - targetSize.height
        frame.size = targetSize
        if let visible = visibleFrame(window) {
            frame = SettingsPaneMetrics.lifted(frame, into: visible)
        }
        window.setFrame(frame, display: true, animate: window.isVisible)
    }

    /// Loads an SF Symbol for a tab item, logging and asserting on a typo while
    /// degrading to no image in Release (per the project's defensive-unwrap rule).
    private static func symbol(_ name: String) -> NSImage? {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
            logger.log(.fault, "Missing SF Symbol '\(name, privacy: .public)' for Settings tab")
            assertionFailure("Missing SF Symbol: \(name)")
            return nil
        }
        return image
    }
}
