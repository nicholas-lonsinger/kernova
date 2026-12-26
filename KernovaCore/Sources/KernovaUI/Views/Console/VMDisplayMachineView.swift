import Cocoa
import KernovaCore
import KernovaLogging
import Virtualization

/// The VM's screen, which takes a guest drag over when the pointer leaves it
/// holding the press.
///
/// A press that began here and is dragged clear of the display
/// (``departureMargin``) asks the host to take the guest's drag over — on every
/// drag event there, so an offer that lands after the pointer left still takes
/// over. From then until the take settles, no
/// physical drag or mouse-up reaches the guest: each is withheld and drives the
/// take, and the guest sees only what the take injects. A take that fails, or
/// one the pointer comes back inside the display before the Mac session
/// begins, hands the rest of the press back, looking again for a drag to take;
/// once a session carries it, the take drives the guest pointer until it
/// releases. A guest with no catcher has its drag cancelled by Escape, and its
/// button released, before the session begins.
///
/// `VZVirtualMachineView` receives a press as ordinary `mouseDown`/
/// `mouseDragged`/`mouseUp` calls and runs no tracking loop of its own, and a
/// constructed event handed to them reaches the guest: observed on a macOS 27.2
/// host with a macOS 26.6.2 guest (2026-10-14), and, for constructed key events
/// too, the app neither active nor its window key, on a macOS 27.3 host with
/// Ubuntu 26.04.1 and Fedora 45 guests (2026-12-21); not documented —
/// `VZVirtualMachineView.h` says nothing about constructed events.
@MainActor
class VMDisplayMachineView: VZVirtualMachineView, GuestDragDisplay {
    /// Where the display's file transfers go, resolved at each press.
    var transferHost: () -> (any VMDisplayTransferHosting)? = { nil }

    /// Where the current left press stands.
    private enum Press {
        /// No press, or one whose take released the guest's button: what is
        /// left of it reaches the guest no more.
        case idle
        /// A press that began here, forwarded to the guest while it looks for
        /// a drag to take over.
        case tracking
        /// The guest's drag is being taken over; the press is withheld.
        case taking(any GuestDragTaking)
        /// A Mac drag session carries the rest of the press, and the take
        /// drives the guest pointer until it releases.
        case carried(any GuestDragTaking)
    }

    private var press: Press = .idle

    /// The physical drag event being withheld right now — what a Mac drag
    /// session begins from.
    private var withheldDrag: NSEvent?

    /// Where the last event this view sent the guest put its pointer, which
    /// is where a release goes. Each press's `mouseDown` sets it before any
    /// take can exist.
    private var guestPointer = NSPoint.zero

    /// Where the drag left the display: the last physical event forwarded, or
    /// the last point a Mac session put the guest pointer over the display.
    /// Each press's `mouseDown` sets it before any take can exist.
    private var exitPoint = NSPoint.zero

    /// How far in from each edge of the display a nudge holds the guest
    /// pointer, so an auto-hidden Dock or a hot corner in the guest does not
    /// fire.
    private static let nudgeInset: CGFloat = 8

    /// How far past the display's edges a drag goes before it is taken over: a
    /// drag meant for something at the guest's edge often crosses it, and a
    /// guest with no catcher loses the drag once it is taken.
    private static let departureMargin: CGFloat = 24

    /// Whether the guest gets system hot keys while this view has the
    /// keyboard: what the VM's setting asks for now.
    var sendsSystemKeysWhileFocused = false {
        didSet { captureSystemKeysWhileFocused() }
    }

    /// The machine this view has had the keyboard for.
    private weak var machineGivenKeyboard: VZVirtualMachine?

    private var firstResponderObservation: NSKeyValueObservation?
    private var keyWindowObservation: HostNotification.Observation?

    private static let logger = KernovaLogger(
        subsystem: "app.kernova", category: "VMDisplayMachineView")

    // MARK: - The press

    override func mouseDown(with event: NSEvent) {
        switch press {
        case .taking(let take), .carried(let take): take.displayAbandoned()
        case .idle, .tracking: break
        }
        press = .tracking
        transferHost()?.displayPressBegan()
        forwardPhysical(event)
    }

    override func mouseDragged(with event: NSEvent) {
        switch press {
        case .tracking:
            guard isClearOfDisplay(event), let take = transferHost()?.takeGuestDrag(display: self)
            else { return forwardPhysical(event) }
            // Withheld from here: the guest's pointer stays where the last
            // forwarded event put it until the take moves it.
            press = .taking(take)
        case .taking(let take):
            if isOverDisplay(event) {
                take.pointerReturned()
            } else {
                withheldDrag = event
                take.withheldDrag()
                withheldDrag = nil
            }
            if case .tracking = press { forwardPhysical(event) }
        case .idle, .carried:
            // A press whose release was injected, or one a Mac session owns:
            // one more drag would move a guest pointer the take now drives.
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        switch press {
        case .taking(let take):
            take.withheldMouseUp()
            // A take that failed hands this release back to the guest; one
            // that released injected its own, and a second would be a second
            // drop.
            if case .tracking = press { forwardPhysical(event) }
        case .tracking:
            forwardPhysical(event)
        case .idle, .carried:
            break
        }
        if case .carried = press { return }
        press = .idle
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        followKeyboard()
        guard window == nil else { return }
        switch press {
        case .taking(let take), .carried(let take):
            press = .idle
            take.displayAbandoned()
        case .idle, .tracking:
            break
        }
    }

    /// Whether `event` lies over the display, its edges included: AppKit
    /// reports a full-screen window's top row at `maxY`, which
    /// `NSRect.contains` leaves out.
    private func isOverDisplay(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        return (bounds.minX...bounds.maxX).contains(point.x)
            && (bounds.minY...bounds.maxY).contains(point.y)
    }

    /// Whether `event` lies farther than ``departureMargin`` past the display.
    private func isClearOfDisplay(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        return !bounds.insetBy(dx: -Self.departureMargin, dy: -Self.departureMargin).contains(point)
    }

    // MARK: - Keyboard

    /// Called by whoever gives this view its machine or takes it away.
    ///
    /// An observer on `virtualMachine` would run inside
    /// `-[VZVirtualMachineView dealloc]`, which sets the property (crash
    /// report, macOS 27.3.1, 2026-12-24).
    func machineChanged() {
        keyboardStateChanged()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        keyboardStateChanged()
    }

    /// Follows the first responder of the window this view is in, and which
    /// window is key.
    private func followKeyboard() {
        firstResponderObservation = window?.observe(\.firstResponder, options: [.initial]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.keyboardStateChanged() }
        }
        keyWindowObservation =
            window == nil
            ? nil
            : HostNotification(center: .default, name: NSWindow.didBecomeKeyNotification)
                .observe { [weak self] in self?.keyboardStateChanged() }
        captureSystemKeysWhileFocused()
    }

    /// Has the framework take system hot keys only while this view is first
    /// responder.
    private func captureSystemKeysWhileFocused() {
        // With the property left on, `VZVirtualMachineView` goes on sending the
        // guest ⌘Q and ⌥⌘Q after it stops being first responder, hidden
        // included, until its window stops being key: observed on macOS 27.3.1
        // with an Ubuntu 26.04.1 guest (2026-12-25); not documented —
        // `VZVirtualMachineView.h` says only that the property sends "certain
        // system hot keys" to the guest.
        capturesSystemKeys = sendsSystemKeysWhileFocused && window?.firstResponder === self
    }

    /// Follows the keyboard with the system-key capture, records the machine
    /// as given the keyboard while this view holds it, by whatever route, and
    /// otherwise sees to it that it is.
    private func keyboardStateChanged() {
        captureSystemKeysWhileFocused()
        if window?.firstResponder === self {
            machineGivenKeyboard = virtualMachine
        } else if virtualMachine !== machineGivenKeyboard {
            // A turn later: this runs inside other code's own change of first
            // responder, and ahead of a focus the code attaching the machine
            // goes on to give it.
            Task { [weak self] in self?.giveMachineFirstKeyboard() }
        }
    }

    /// Makes this view first responder and hands the keyboard straight back,
    /// once for each machine it shows, while it is visible in the key window
    /// and no text is being edited there.
    private func giveMachineFirstKeyboard() {
        // A macOS 27.3 or 27.3.1 guest loses its display mode, and is drawn too
        // large, when a real click is what first makes its view first
        // responder; after a `makeFirstResponder` handed back in the same turn,
        // the later click leaves the mode alone. Observed 2026-12-23 and -24 on
        // a macOS 27.3.1 host with a bare `VZVirtualMachineView`; not
        // documented. Upstream record: issue #2355.
        guard let virtualMachine, virtualMachine !== machineGivenKeyboard,
            let window, window.isKeyWindow, !isHiddenOrHasHiddenAncestor,
            !(window.firstResponder is NSText)
        else { return }
        let holder = window.firstResponder
        guard window.makeFirstResponder(self) else { return }
        window.makeFirstResponder(holder)
        Self.logger.log(.notice, "Gave the machine its first keyboard focus and handed it back")
    }

    // MARK: - GuestDragDisplay

    func injectNudge(_ nudge: GuestDragNudge) {
        inject(.leftMouseDragged, at: nudgePoint(nudge))
    }

    func injectDrag(at point: CGPoint) {
        exitPoint = point
        inject(.leftMouseDragged, at: point)
    }

    func returnToExitPoint() {
        guard exitPoint != guestPointer else { return }
        inject(.leftMouseDragged, at: exitPoint)
    }

    func injectCancel() {
        guard let down = makeEscape(.keyDown), let up = makeEscape(.keyUp) else { return }
        super.keyDown(with: down)
        super.keyUp(with: up)
    }

    func injectRelease() {
        press = .idle
        injectReleaseKeepingPress()
    }

    func injectReleaseKeepingPress() {
        inject(.leftMouseUp, at: guestPointer)
    }

    func beginHostSession(carrying take: any GuestDragTaking) -> Bool {
        guard let event = withheldDrag, let vmID = transferHost()?.id else { return false }
        let source = DisplayDragOutSource(vmID: vmID, take: take)
        let location = convert(event.locationInWindow, from: nil)
        guard
            startDraggingSession(
                with: source.draggingItems(centeredAt: location), event: event, source: source)
        else { return false }
        press = .carried(take)
        return true
    }

    func resumeTracking() {
        guard case .taking = press else { return }
        press = .tracking
    }

    // MARK: - Reaching the guest

    /// Hands `event` to `VZVirtualMachineView`, which sends it to the guest —
    /// the one place a left-button event reaches the guest from this view.
    func forward(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown: super.mouseDown(with: event)
        case .leftMouseDragged: super.mouseDragged(with: event)
        case .leftMouseUp: super.mouseUp(with: event)
        default: break
        }
    }

    /// Forwards one of the user's own events, which leaves the guest pointer
    /// where the drag will have left the display.
    private func forwardPhysical(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guestPointer = point
        exitPoint = point
        forward(event)
    }

    /// Sends the guest a constructed `type` event at `point`.
    private func inject(_ type: NSEvent.EventType, at point: NSPoint) {
        guard let event = makeEvent(type, at: point) else { return }
        guestPointer = point
        forward(event)
    }

    /// Begins the Mac drag session, reporting whether it began.
    ///
    /// The frame of each item may lie outside the view's visible rect, which
    /// `NSView.h` names as the session's clip rect: the pointer has left the
    /// display by the time a session begins.
    func startDraggingSession(
        with items: [NSDraggingItem], event: NSEvent, source: any NSDraggingSource
    ) -> Bool {
        guard window != nil else { return false }
        _ = beginDraggingSession(with: items, event: event, source: source)
        return true
    }

    /// Where `nudge` puts the guest pointer, in this view's coordinates.
    func nudgePoint(_ nudge: GuestDragNudge) -> NSPoint {
        let inset = Self.nudgeInset
        let base = NSPoint(
            x: min(max(exitPoint.x, bounds.minX + inset), bounds.maxX - inset),
            y: min(max(exitPoint.y, bounds.minY + inset), bounds.maxY - inset))
        switch nudge {
        case .exitPoint:
            return base
        case .offset:
            return NSPoint(
                x: base.x + (bounds.midX >= base.x ? 1 : -1),
                y: base.y + (bounds.midY >= base.y ? 1 : -1))
        }
    }

    private func makeEscape(_ type: NSEvent.EventType) -> NSEvent? {
        let escape = "\u{1b}"
        let event = NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window?.windowNumber ?? 0, context: nil, characters: escape,
            charactersIgnoringModifiers: escape, isARepeat: false, keyCode: 53)
        if event == nil {
            Self.logger.log(.fault, "Could not construct a \(type.rawValue, privacy: .public) key event")
            assertionFailure("NSEvent.keyEvent returned nil for Escape")
        }
        return event
    }

    private func makeEvent(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent? {
        let event = NSEvent.mouseEvent(
            with: type, location: convert(point, to: nil), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window?.windowNumber ?? 0, context: nil, eventNumber: 0,
            clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
        if event == nil {
            Self.logger.log(.fault, "Could not construct a \(type.rawValue, privacy: .public) mouse event")
            assertionFailure("NSEvent.mouseEvent returned nil for a left-button event")
        }
        return event
    }
}
