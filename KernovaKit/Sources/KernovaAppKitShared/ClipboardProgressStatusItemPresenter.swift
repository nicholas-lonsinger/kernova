import AppKit
import KernovaKit
import KernovaLogging
import KernovaTransferProgress

/// Presents a transfer's progress readout inside a menu-bar status item's
/// dropdown, and reveals it once in the status item's callout so it is seen
/// without a click. A click on the status item while a wait holds the main
/// thread shows it in the callout too (``StatusItemCalloutSlot/readoutForClick``).
///
/// A status-item controller keeps its own icon and menu structure, drives this
/// from its `menuNeedsUpdate`, rings its icon through ``ringed(_:)``, and reads
/// ``summary`` back for anything else it shows of the readout.
@MainActor
public final class ClipboardProgressStatusItemPresenter {
    private static let logger = KernovaLogger(
        subsystem: "app.kernova", category: "ClipboardProgressStatusItem")

    private let menu: NSMenu
    /// The status item's popover slot, which the reveal shows its callout in.
    private let slot: any StatusItemCalloutSlot

    /// Stops the operation the readout is showing, named by the identity that
    /// readout carried. `nil` leaves every readout without a Cancel button.
    private let onCancel: ((ClipboardTransferOperationID) -> Void)?

    /// The transfer report last applied.
    private var report = ClipboardTransferReport.idle
    /// The readout on screen, or `nil` when there is none.
    private var readout: ClipboardTransferReadout? { report.shown }

    /// The one-line summary of the readout on screen, or `nil` when there is
    /// none.
    public var summary: String? {
        readout.map { ClipboardProgressFormat.summary($0, pendingBehind: report.pendingBehind) }
    }

    /// The dropdown's live readout, built on first use and then kept so it
    /// updates in place rather than being rebuilt under the cursor.
    private lazy var dropdownReadout = ClipboardProgressReadoutView(surface: .dropdownItem)
    private lazy var item: NSMenuItem = {
        let item = NSMenuItem()
        item.view = dropdownReadout
        item.isEnabled = false
        return item
    }()
    private let separator = NSMenuItem.separator()

    /// The callout's live readout, kept the same way.
    private lazy var calloutReadout = ClipboardProgressReadoutView(surface: .callout)
    private lazy var calloutContent: NSViewController = {
        let content = NSViewController()
        content.view = calloutReadout
        content.preferredContentSize = calloutReadout.frame.size
        return content
    }()
    /// The callout's showing, kept after it ends so the readout clearing can
    /// close it without closing whatever replaced it.
    private var calloutShowing: TransientStatusItemPopover.Showing?
    /// Whether a click, rather than the reveal, put ``calloutShowing`` up.
    private var calloutShownByClick = false

    private var autoReveal = ClipboardProgressAutoReveal()

    /// What the reveal's last line recorded: a line is written when this
    /// changes, never per readout.
    private var loggedReveal: RevealRecord?

    /// What the reveal's revisit is timed on.
    private let clock: any EngineClock
    /// When ``readout`` was delivered, so a revisit can age it to the moment
    /// it runs.
    private var deliveredAt: EngineInstant
    /// The one revisit armed for an operation whose readout earns its reveal by
    /// running time alone.
    private var revisit: (operation: ClipboardTransferOperationID, task: Task<Void, Never>)?

    /// Creates a presenter bound to a status item's dropdown and its popover
    /// slot.
    ///
    /// `onCancel` stops the operation whose identity it is handed — the one the
    /// readout on screen was rendered for; the button appears only while that
    /// readout reports itself cancellable.
    public init(
        menu: NSMenu, slot: any StatusItemCalloutSlot,
        onCancel: ((ClipboardTransferOperationID) -> Void)? = nil,
        clock: any EngineClock = makePlatformEngineClock()
    ) {
        self.menu = menu
        self.slot = slot
        self.onCancel = onCancel
        self.clock = clock
        self.deliveredAt = clock.now
        slot.readoutForClick = { [weak self] in self?.showCalloutForClick() }
    }

    /// Applies the transfer report the domain host just published, showing its
    /// ``ClipboardTransferReport/shown`` readout.
    ///
    /// A running operation renders its live readout; one that completed or was
    /// cancelled keeps its bar where it stopped, says how it ended, and has no
    /// Cancel button — there is nothing left to stop. A refusal has no bar at
    /// all: its surface is the notice and the dropdown's per-VM line.
    public func apply(_ report: ClipboardTransferReport) {
        self.report = report
        let rendered = readout
        deliveredAt = clock.now
        if let rendered {
            let id = rendered.snapshot.operationID
            let allowsCancel = if case .running(let snapshot) = rendered { snapshot.isCancellable } else { false }
            dropdownReadout.apply(rendered, pendingBehind: report.pendingBehind)
            dropdownReadout.onCancel =
                allowsCancel
                ? cancelHandler(for: id, closingSurface: { [weak self] in self?.menu.cancelTracking() })
                : nil
            calloutReadout.apply(rendered, pendingBehind: report.pendingBehind)
            calloutReadout.onCancel =
                allowsCancel
                ? cancelHandler(for: id, closingSurface: { [weak self] in self?.dismissCallout() })
                : nil
        }
        syncItems()
        if rendered == nil {
            let closed = dismissCallout()
            loggedReveal = nil
            Self.logger.log(
                .notice,
                "Readout cleared — callout \(closed ? "dismissed" : "not up", privacy: .public)")
        }
        revealIfEarned(running)
    }

    /// The readout on screen while it is of a running operation, the only kind
    /// the callout reveals itself for.
    private var running: ClipboardProgressSnapshot? {
        guard case .running(let snapshot) = readout else { return nil }
        return snapshot
    }

    /// The click handler installed on a readout: close the surface the user
    /// clicked in, then cancel the operation that readout was rendered for.
    ///
    /// `id` is bound here rather than resolved at click time, so the click stops
    /// what the user was looking at even if a newer transfer has published since.
    ///
    /// The surface goes first because the cancel's own effect on the readout
    /// arrives asynchronously — the transfers abort, the session ends below
    /// 100 %, and the linger clears it — so leaving it up would strand the user
    /// in front of a readout that keeps ticking for a moment after they stopped
    /// it.
    private func cancelHandler(
        for id: ClipboardTransferOperationID, closingSurface: @escaping () -> Void
    ) -> (() -> Void)? {
        guard let onCancel else { return nil }
        return {
            closingSurface()
            onCancel(id)
        }
    }

    /// `icon`, a template symbol, with the readout's progress ring drawn around
    /// it while a readout is on screen; `icon` itself otherwise.
    public func ringed(_ icon: NSImage) -> NSImage {
        guard let readout else { return icon }
        return icon.withProgressRing(fraction: readout.snapshot.fractionComplete)
    }

    /// Inserts the readout rows at the top of a dropdown being rebuilt, when a
    /// transfer is live.
    ///
    /// Call from the controller's `menuNeedsUpdate`.
    public func insertItemsIfActive() {
        guard readout != nil else { return }
        insertItems()
    }

    // MARK: - Private

    /// Shows the readout in the callout for the user's click, until the readout
    /// clears or its Cancel closes it; nil when there is no readout.
    private func showCalloutForClick() -> TransientStatusItemPopover.ShowResult? {
        guard let readout else { return nil }
        let result = showCallout(of: readout.snapshot.operationID)
        if case .shown(let showing) = result {
            calloutShowing = showing
            calloutShownByClick = true
            log(.shown, skip: nil, readout: readout.snapshot, dropdownOpen: slot.isDropdownOpen)
        }
        return result
    }

    /// Shows the callout for `operation`, whose end while another callout covers
    /// it is what keeps it from coming back.
    private func showCallout(of operation: ClipboardTransferOperationID)
        -> TransientStatusItemPopover.ShowResult
    {
        slot.show(
            calloutContent,
            as: .heldByOwner(resumes: { [weak self] in
                self?.report.running.contains { $0.operationID == operation } ?? false
            }))
    }

    /// Adds or removes the readout rows from a dropdown that is already on
    /// screen; a closed one is rebuilt by `menuNeedsUpdate` when it next opens.
    private func syncItems() {
        guard slot.isDropdownOpen else { return }
        if readout != nil {
            insertItems()
        } else {
            removeItems()
        }
    }

    private func insertItems() {
        guard menu.index(of: item) < 0 else { return }
        menu.insertItem(item, at: 0)
        menu.insertItem(separator, at: 1)
    }

    private func removeItems() {
        for menuItem in [separator, item] where menu.index(of: menuItem) >= 0 {
            menu.removeItem(menuItem)
        }
    }

    /// Ends the readout's callout, up or covered by another; `false` when it was
    /// not up.
    @discardableResult
    private func dismissCallout() -> Bool {
        guard let showing = calloutShowing else { return false }
        calloutShowing = nil
        return slot.dismiss(showing)
    }

    /// Runs the reveal decision for the current readout, showing the callout
    /// when the readout earns it.
    private func revealIfEarned(_ readout: ClipboardProgressSnapshot?) {
        guard let readout else { return armRevisit(for: nil) }
        let dropdownOpen = slot.isDropdownOpen
        var skip: TransientStatusItemPopover.SkipReason?
        let decision = autoReveal.readoutChanged(readout, dropdownIsOpen: dropdownOpen) {
            switch showCallout(of: readout.operationID) {
            case .shown(let showing):
                calloutShowing = showing
                calloutShownByClick = false
                return true
            case .skipped(let reason):
                skip = reason
                return false
            }
        }
        armRevisit(for: readout)
        log(decision, skip: skip, readout: readout, dropdownOpen: dropdownOpen)
    }

    /// Keeps one revisit armed for the moment `readout` earns its reveal by
    /// running time alone, and none once it clears, its reveal is spent, or it
    /// no longer would.
    ///
    /// A wait delivers no updates, so without the revisit a readout delivered
    /// just under the elapsed floor would hold its callout back until the wait
    /// ends. An update for the operation already armed keeps its revisit, which
    /// decides on whatever readout is current when it runs.
    private func armRevisit(for readout: ClipboardProgressSnapshot?) {
        guard let readout, let wait = autoReveal.secondsUntilEarned(readout) else {
            revisit?.task.cancel()
            revisit = nil
            return
        }
        if revisit?.operation == readout.operationID { return }
        revisit?.task.cancel()
        let task = clock.schedule(after: wait) { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return }
            self.revisit = nil
            guard let running = self.running else { return }
            self.revealIfEarned(running.aged(by: self.deliveredAt.seconds(to: self.clock.now)))
        }
        revisit = (readout.operationID, task)
    }

    /// What a reveal line records of one readout.
    private struct RevealRecord: Equatable {
        let operation: ClipboardTransferOperationID
        let callout: String
        let skip: TransientStatusItemPopover.SkipReason?
        let dropdownOpen: Bool
    }

    /// Records the decision with the inputs that made it, when what it records
    /// differs from the last line: an operation's first readout, its callout
    /// going up or down, a reveal skipped for a new reason, the dropdown opening
    /// or closing.
    private func log(
        _ decision: ClipboardProgressRevealDecision, skip: TransientStatusItemPopover.SkipReason?,
        readout: ClipboardProgressSnapshot, dropdownOpen: Bool
    ) {
        let callout =
            switch calloutShowing.map({ slot.holds($0) }) {
            case true?: calloutShownByClick ? "shown by a click" : "shown by the reveal"
            case false?, nil: "not up"
            }
        let record = RevealRecord(
            operation: readout.operationID, callout: callout, skip: skip, dropdownOpen: dropdownOpen)
        guard record != loggedReveal else { return }
        loggedReveal = record
        let skipped = skip.map { " — skipped: \($0)" } ?? ""
        Self.logger.log(
            .notice,
            """
            Readout callout \(String(describing: decision), privacy: .public)\(skipped, privacy: .public) — \
            gesture=\(String(describing: readout.gesture), privacy: .public), \
            elapsed=\(ClipboardProgressLogFormat.logSeconds(readout.elapsedSeconds), privacy: .public), \
            remaining=\(ClipboardProgressLogFormat.logSeconds(readout.secondsRemaining), privacy: .public), \
            \(ClipboardProgressLogFormat.logBytes(transferred: readout.bytesTransferred, total: readout.totalBytes, known: readout.bytesKnown), privacy: .public), \
            menuOpen=\(dropdownOpen, privacy: .public), callout=\(callout, privacy: .public)
            """
        )
    }
}
