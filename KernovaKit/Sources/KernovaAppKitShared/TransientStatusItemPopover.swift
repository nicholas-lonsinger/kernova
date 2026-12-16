import AppKit
import KernovaKit
import KernovaLogging

/// How long a callout stays in the status item's slot, which follows from the
/// kind of thing it says.
public enum CalloutLifetime: Sendable {
    /// Up until its owner dismisses it: a transfer's live readout. A callout
    /// that takes the slot from it only covers it: once that one ends, this one
    /// comes back if `resumes`, read at that moment, says so, and ends otherwise.
    case heldByOwner(resumes: @MainActor @Sendable () -> Bool)
    /// Information, which goes away by itself after `seconds`.
    case informational(seconds: TimeInterval)
    /// An error, which stays until the user clicks it or the status item, or
    /// until the failure it reports stops standing, which `stands` reads from
    /// wherever that failure is held. `announcement` is what VoiceOver speaks
    /// as it goes up.
    case error(announcement: String, stands: @MainActor @Sendable () -> Bool)

    /// Where the kind stands when callouts compete for the slot: a callout
    /// takes the slot from one of the same or a lower standing, and is skipped
    /// while one of a higher standing is up. An error outranks information,
    /// so nothing but a newer error takes an unread one down.
    fileprivate var standing: Int {
        switch self {
        case .heldByOwner: 0
        case .informational: 1
        case .error: 2
        }
    }
}

/// A status item's one callout slot, as the readout presenter uses it.
///
/// It has no unscoped dismissal: a holder ends only its own showing.
@MainActor
public protocol StatusItemCalloutSlot: AnyObject {
    /// Whether the status item's dropdown is on screen.
    var isDropdownOpen: Bool { get }

    /// Shows `content` for `lifetime`, and says whether it went up; the caller
    /// logs the outcome.
    func show(_ content: NSViewController, as lifetime: CalloutLifetime)
        -> TransientStatusItemPopover.ShowResult

    /// Ends `showing`, up or covered, and says whether its callout was up.
    @discardableResult
    func dismiss(_ showing: TransientStatusItemPopover.Showing) -> Bool

    /// Whether `showing`'s callout is the one up.
    func holds(_ showing: TransientStatusItemPopover.Showing) -> Bool

    /// Shows the transfer readout in the callout for a click on the status item made while a wait holds the main
    /// thread, and says whether it went up; nil when there is no readout. The readout's presenter sets it.
    var readoutForClick: (() -> TransientStatusItemPopover.ShowResult?)? { get set }
}

/// The menu-bar status item's one popover slot: a callout anchored to the
/// item's button, for whatever Kernova shows there without the user asking.
///
/// Every callout shares the anchor, so they share the slot, and which callout
/// holds it follows ``CalloutLifetime``'s standing. A callout is non-modal and
/// stays up through clicks elsewhere, which go to whatever was clicked, and
/// through Kernova re-hosting the status item (``rehost(_:)``); the status
/// item's menu opens only from the user's own click.
///
/// Once its owner hands it the dropdown (``attachDropdown()``), the menu is
/// attached exactly while no callout is up and no wait holds the main thread
/// (`NestedEventLoopWait`), decided afresh whenever either changes: menu
/// tracking entered under a wait holds the callback's return — a paste's file —
/// until the menu closes. A click on the status item with the menu detached
/// empties the slot, a covered callout included, and opens the menu. While a
/// wait holds the main thread it opens no menu: it closes the callout that is
/// up, or with none up shows the transfer readout in the callout
/// (``StatusItemCalloutSlot/readoutForClick``), if there is one.
@MainActor
public final class TransientStatusItemPopover: NSObject, StatusItemCalloutSlot {
    /// One callout's time in the slot, handed to whoever showed it.
    public struct Showing: Hashable, Sendable {
        fileprivate let serial: UInt64
    }

    /// Why the slot skipped a callout.
    public enum SkipReason: Equatable, Sendable, CustomStringConvertible {
        /// The status item can't carry a popover: hidden by the app, dropped
        /// from a crowded menu bar, or with its dropdown already open.
        case unreachable(visible: Bool, onScreen: Bool, menuOpen: Bool)
        /// A callout of a higher standing is up.
        case outranked

        /// The reason as a log line names it.
        public var description: String {
            switch self {
            case .unreachable(let visible, let onScreen, let menuOpen):
                "visible=\(visible), onScreen=\(onScreen), menuOpen=\(menuOpen)"
            case .outranked:
                "a callout that outranks it is up"
            }
        }
    }

    /// What became of a ``show(_:as:)``.
    public enum ShowResult: Equatable, Sendable {
        /// The callout went up, for this showing.
        case shown(Showing)
        /// The callout did not go up.
        case skipped(SkipReason)
    }

    /// The callouts in the slot: at most one its owner holds, and at most one
    /// information or error, which covers it.
    @MainActor
    struct Tenancy {
        /// One callout in the slot.
        struct Callout {
            let showing: Showing
            let lifetime: CalloutLifetime
            let content: NSViewController
        }

        /// What ending a showing did to the slot.
        enum Ending {
            /// Nothing: the showing had ended already.
            case alreadyEnded
            /// The showing's callout was covered, and the one covering it stays up.
            case endedCovered
            /// The showing's callout was up, and nothing is now.
            case emptied
            /// The showing's callout was up, and the one it covered is now.
            case uncovered(Callout)
        }

        private var lastSerial: UInt64 = 0
        private var held: Callout?
        private var covering: Callout?

        /// The callout on screen, or `nil` when the slot is empty.
        var up: Callout? { covering ?? held }

        /// Puts a new showing of `lifetime` up with what `content` makes for it
        /// — or returns `nil`, leaving the slot as it was, when a callout of a
        /// higher standing is up.
        mutating func begin(
            _ lifetime: CalloutLifetime, content: (Showing) -> NSViewController
        ) -> Callout? {
            if let up, up.lifetime.standing > lifetime.standing { return nil }
            lastSerial += 1
            let showing = Showing(serial: lastSerial)
            let callout = Callout(showing: showing, lifetime: lifetime, content: content(showing))
            switch lifetime {
            case .heldByOwner: held = callout
            case .informational, .error: covering = callout
            }
            return callout
        }

        /// The showing up whose failure no longer stands, or `nil`.
        func retired() -> Showing? {
            guard let up, case .error(_, let stands) = up.lifetime, !stands() else { return nil }
            return up.showing
        }

        /// Ends `showing`, and the callout it covered unless that one resumes.
        mutating func end(_ showing: Showing) -> Ending {
            if held?.showing == showing {
                held = nil
                return covering == nil ? .emptied : .endedCovered
            }
            guard covering?.showing == showing else { return .alreadyEnded }
            covering = nil
            guard let held, case .heldByOwner(let resumes) = held.lifetime, resumes() else {
                self.held = nil
                return .emptied
            }
            return .uncovered(held)
        }

        /// Empties the slot, whatever was in it.
        mutating func endAll() {
            held = nil
            covering = nil
        }
    }

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "TransientStatusItemPopover")

    private let statusItem: NSStatusItem
    /// The dropdown, detached while a popover is up or a wait holds the main thread.
    private let menu: NSMenu
    private let isDropdownOpenProvider: () -> Bool

    private let presenter = PopoverPresenter()
    private var tenancy = Tenancy()
    /// Whether the status item is being re-hosted, whose close of the popover
    /// up ends nothing.
    private var rehosting = false
    /// Auto-dismiss timer for the popover currently up; cancelled when it closes
    /// earlier or a newer callout takes the slot.
    private var dismissTask: Task<Void, Never>?

    /// Creates the slot for `statusItem`, whose dropdown is `menu`.
    ///
    /// `isDropdownOpen` reports whether that dropdown is on screen, which
    /// `NSMenu` doesn't expose.
    public init(statusItem: NSStatusItem, menu: NSMenu, isDropdownOpen: @escaping () -> Bool) {
        self.statusItem = statusItem
        self.menu = menu
        self.isDropdownOpenProvider = isDropdownOpen
        super.init()
        // The backstop for a close this type didn't initiate; a close that a
        // newer callout has already replaced leaves the detachment in place.
        presenter.onClose = { [weak self] in
            guard let self, !self.rehosting, !self.presenter.isShown else { return }
            self.tenancy.endAll()
            self.syncMenuAttachment()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(syncMenuAttachment), name: NestedEventLoopWait.holdChanged, object: nil)
    }

    /// Takes over the status item's dropdown, which its owner sets nowhere
    /// else: attached from now on exactly while no callout is up and no wait
    /// holds the main thread.
    public func attachDropdown() {
        syncMenuAttachment()
    }

    public var readoutForClick: (() -> ShowResult?)?

    /// Whether the status item's dropdown is on screen.
    public var isDropdownOpen: Bool { isDropdownOpenProvider() }

    /// Shows `content` for `lifetime`.
    ///
    /// An error's content is wrapped so a click anywhere on it dismisses it,
    /// and VoiceOver announces it, reaches it as one button and dismisses it
    /// by pressing that button.
    ///
    /// Logs nothing: the caller logs the outcome at the level its own rate
    /// calls for.
    public func show(_ content: NSViewController, as lifetime: CalloutLifetime) -> ShowResult {
        let visible = statusItem.isVisible
        let onScreen = statusItem.isButtonOnScreen
        let dropdownOpen = isDropdownOpen
        guard statusItem.button != nil, visible, onScreen, !dropdownOpen else {
            return .skipped(.unreachable(visible: visible, onScreen: onScreen, menuOpen: dropdownOpen))
        }
        let begun = tenancy.begin(lifetime) { showing in
            guard case .error(let announcement, _) = lifetime else { return content }
            return ClickToDismissCalloutController(
                content: content, label: announcement, onDismiss: { [weak self] in self?.dismiss(showing) })
        }
        guard let callout = begun else {
            return .skipped(.outranked)
        }

        // Re-arm cleanly if a prior callout is still up.
        dismissTask?.cancel()
        dismissTask = nil

        // With `statusItem.menu` assigned, `NSPopover.show(relativeTo:)` against
        // the status-item button pops the menu open by itself (observed on macOS 26
        // on every soft quit, the cursor nowhere near the item), and that open
        // dismisses the popover through the controller's `menuNeedsUpdate` within
        // a frame.
        syncMenuAttachment()

        if case .informational(let seconds) = lifetime {
            dismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.dismiss(callout.showing)
            }
        }
        present(callout)
        if case .error(let announcement, _) = lifetime {
            NSAccessibility.post(
                element: callout.content.view, notification: .announcementRequested,
                userInfo: [
                    .announcement: announcement,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ])
        }
        return .shown(callout.showing)
    }

    /// Puts `callout`'s popover up from the status item's button, in place of
    /// the one up; with no button to anchor it, empties the slot.
    private func present(_ callout: Tenancy.Callout) {
        guard let button = statusItem.button else { return dismiss() }
        // A `.transient` popover closes when the app deactivates (see
        // `PopoverPresenter`'s `onClose` doc), and a callout outlives that: a
        // soft quit deactivates the app moments after the reminder shows, acting
        // on a clipboard refusal means switching to another app to retry the
        // paste, and a transfer's readout runs while the user works elsewhere.
        // The lifetime, a click on the status item, and the content's own
        // controls bound the lifetime instead.
        presenter.show(
            content: callout.content, from: button, preferredEdge: .minY, behavior: .applicationDefined,
            contentSize: nil)
    }

    /// Runs `change`, which re-hosts the status item's button — an activation
    /// policy change does — and puts the callout up back up after it.
    ///
    /// A popover closes once its anchor moves to another window, and the close
    /// a re-host brings ends nothing: the callout goes back up from the
    /// re-hosted button, its showing and its timer unchanged.
    public func rehost(_ change: () -> Void) {
        rehosting = true
        defer { rehosting = false }
        change()
        guard let up = tenancy.up else { return }
        presenter.close()
        present(up)
    }

    /// Dismisses the error up when the failure it reports no longer stands.
    ///
    /// Call whenever what an error's `stands` reads may have changed.
    public func failuresChanged() {
        guard let retired = tenancy.retired() else { return }
        dismiss(retired)
    }

    /// Ends `showing`, so an owner never closes a newer callout that took the
    /// slot from its own, and puts the callout it covered back up if that one
    /// resumes.
    ///
    /// `false` when `showing`'s callout was not up, and so nothing closed.
    @discardableResult
    public func dismiss(_ showing: Showing) -> Bool {
        switch tenancy.end(showing) {
        case .alreadyEnded, .endedCovered:
            return false
        case .emptied:
            close()
        case .uncovered(let callout):
            dismissTask?.cancel()
            dismissTask = nil
            present(callout)
        }
        return true
    }

    public func holds(_ showing: Showing) -> Bool {
        tenancy.up?.showing == showing
    }

    /// Empties the slot, a covered callout included, cancels its auto-dismiss
    /// timer, and reattaches the dropdown unless a wait holds the main thread.
    ///
    /// Idempotent.
    public func dismiss() {
        tenancy.endAll()
        close()
    }

    private func close() {
        dismissTask?.cancel()
        dismissTask = nil
        presenter.close()
        syncMenuAttachment()
    }

    /// Attaches the dropdown exactly while no callout holds the slot and no
    /// wait holds the main thread, routing a click on the status item to
    /// ``statusItemTapped()`` otherwise.
    @objc private func syncMenuAttachment() {
        let attached = tenancy.up == nil && !NestedEventLoopWait.holdsMainThread
        guard attached != (statusItem.menu != nil) else { return }
        statusItem.menu = attached ? menu : nil
        statusItem.button?.target = attached ? nil : self
        statusItem.button?.action = attached ? nil : #selector(statusItemTapped)
    }

    /// Handles a click on the status item while the dropdown is detached: by a
    /// callout up, or by a wait holding the main thread.
    @objc private func statusItemTapped() {
        if let up = tenancy.up {
            guard !NestedEventLoopWait.holdsMainThread else {
                dismiss(up.showing)
                return Self.logger.log(.notice, "A click while a wait holds the main thread closed the callout")
            }
            dismiss()
            // Deferred a tick: popping the menu from inside the button-action
            // callback the same click is still delivering re-enters menu
            // tracking mid-event. By then a wait may hold the main thread.
            return performOnMainRunLoop { [weak self] in
                guard let self, self.statusItem.menu != nil else { return }
                self.statusItem.button?.performClick(nil)
            }
        }
        switch readoutForClick?() {
        case .shown?:
            Self.logger.log(.notice, "A click while a wait holds the main thread showed the transfer readout")
        case .skipped(let reason)?:
            Self.logger.log(
                .notice,
                "A click while a wait holds the main thread opened nothing: the transfer readout was skipped — \(String(describing: reason), privacy: .public)"
            )
        case nil:
            Self.logger.log(.notice, "A click while a wait holds the main thread opened nothing: no transfer readout")
        }
    }
}
