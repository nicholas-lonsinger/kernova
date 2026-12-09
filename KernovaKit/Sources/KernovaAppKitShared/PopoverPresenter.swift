import AppKit

/// Manages a single `NSPopover` lifecycle for one anchor: a view, or a toolbar
/// item.
///
/// One instance corresponds to one popover slot. Calling
/// ``show(content:from:preferredEdge:behavior:contentSize:)`` a second time
/// while the popover is already visible updates it in place instead of
/// dismissing and re-presenting, which avoids the flicker users would otherwise
/// see when the underlying view-model state changed mid-popover.
@MainActor
public final class PopoverPresenter: NSObject, NSPopoverDelegate {
    private var popover: NSPopover?
    /// Holds first responder for content with nothing of its own that takes it.
    private let keyboardHolder = KeyboardHolderView()

    /// Creates a presenter with no popover up.
    public override init() {
        super.init()
    }

    /// Called after a popover this presenter showed has been dismissed by any
    /// means (programmatic ``close()``, click outside, Escape key, app
    /// deactivation under `.transient` behavior).
    ///
    /// A popover ``close()`` dismissed reports here once its close completes,
    /// by which time a newer one may be up, so check ``isShown``.
    public var onClose: (() -> Void)?

    /// Show the popover, or update an already-shown one in place.
    ///
    /// The popover anchors to `anchor.bounds`. `behavior` defaults to
    /// `.transient` (dismisses on any click outside or Esc); `.semitransient`
    /// survives clicks in the parent window, so the popover can host editable
    /// fields. A `nil` `contentSize` preserves the content controller's own
    /// `preferredContentSize`.
    ///
    /// A `.transient` or `.semitransient` popover, which the user asks for, ends a
    /// text field's edit as any click elsewhere does and takes the keyboard from
    /// the view holding it; AppKit returns it to that view as the popover closes.
    /// An `.applicationDefined` one, which comes up on its own, leaves the keyboard
    /// and any edit alone.
    public func show(
        content: NSViewController,
        from anchor: NSView,
        preferredEdge: NSRectEdge = .maxY,
        behavior: NSPopover.Behavior = .transient,
        contentSize: NSSize? = nil
    ) {
        present(content, behavior: behavior, contentSize: contentSize, in: anchor.window, around: anchor) {
            $0.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: preferredEdge)
        }
    }

    /// Shows the popover from `item`, a toolbar item of `window`, or updates an
    /// already-shown one in place, as
    /// ``show(content:from:preferredEdge:behavior:contentSize:)`` does from a view.
    ///
    /// Call it from the item's own action: `NSPopover.show(relativeTo:)` raises
    /// when the item is in no toolbar of a window, and presents from another
    /// affordance in the window when the item is in the toolbar's overflow menu.
    @available(macOS 14.0, *)
    public func show(
        content: NSViewController, from item: NSToolbarItem, in window: NSWindow,
        behavior: NSPopover.Behavior = .transient
    ) {
        present(content, behavior: behavior, contentSize: nil, in: window, around: nil) {
            $0.show(relativeTo: item)
        }
    }

    /// Updates the popover up in place, or puts a new one up through `show`.
    private func present(
        _ content: NSViewController, behavior: NSPopover.Behavior, contentSize: NSSize?,
        in window: NSWindow?, around anchor: NSView?, show: (NSPopover) -> Void
    ) {
        if let contentSize {
            content.preferredContentSize = contentSize
        }

        if let popover, popover.isShown {
            popover.contentViewController = content
            if let contentSize {
                popover.contentSize = contentSize
            }
            return
        }

        endTextEdit(in: window, around: anchor, behavior: behavior)

        let popover = NSPopover()
        popover.behavior = behavior
        popover.delegate = self
        popover.contentViewController = content
        if let contentSize {
            popover.contentSize = contentSize
        }

        show(popover)
        self.popover = popover
        takeKeyboard(for: content, behavior: behavior)
    }

    /// Ends a text field's edit in `window` through the field's own commit path,
    /// and gives the keyboard to the nearest view around `anchor` that takes it —
    /// around the edited field when there is no anchor view, as for a toolbar
    /// item — unless `behavior` is `.applicationDefined`.
    ///
    /// With no such view, nothing holds the keyboard, as after a click on blank
    /// space. A field that refuses to end its edit keeps the keyboard.
    func endTextEdit(in window: NSWindow?, around anchor: NSView?, behavior: NSPopover.Behavior) {
        // Left to the popover, the edit ends as it takes the keyboard, and once it
        // closes keys reach nothing until the next click (observed on macOS 27.2
        // with a sidebar rename).
        guard behavior != .applicationDefined, let window,
            let editor = window.firstResponder as? NSText, editor.isFieldEditor
        else { return }
        let edited = editor.delegate as? NSView
        guard window.makeFirstResponder(nil) else { return }
        var enclosing = (anchor ?? edited)?.superview
        while let view = enclosing, !view.acceptsFirstResponder {
            enclosing = view.superview
        }
        if let enclosing {
            window.makeFirstResponder(enclosing)
        }
    }

    /// Takes the keyboard for `content`'s popover from the view holding it, unless
    /// `behavior` is `.applicationDefined` or that view is in `content`.
    func takeKeyboard(for content: NSViewController, behavior: NSPopover.Behavior) {
        // With no view holding the keyboard there is nothing to take, and taking it
        // has AppKit return it at close to a text field it picks, all its text
        // selected (observed on macOS 26.7 and 27.2).
        guard behavior != .applicationDefined, let window = content.view.window,
            let focused = window.firstResponder as? NSView, !focused.isDescendant(of: content.view)
        else { return }
        // With nothing in the popover accepting first responder, keys go to the
        // parent window's first responder (observed on macOS 26.7 and 27.2 with
        // Full Keyboard Access off). A popover then closes on Escape only if that
        // responder passes the key on, which a guest's display never does.
        content.view.addSubview(keyboardHolder)
        window.makeFirstResponder(keyboardHolder)
    }

    /// Dismisses the popover if visible; idempotent.
    public func close() {
        popover?.performClose(nil)
        popover = nil
    }

    /// `true` when a popover is currently visible.
    public var isShown: Bool {
        popover?.isShown == true
    }

    // MARK: - NSPopoverDelegate

    /// Forgets the popover that closed, if it is the one up, and reports the
    /// close through ``onClose``.
    ///
    /// `NSPopoverDelegate` is not declared `@MainActor` by the framework, so this
    /// enters from any actor context; AppKit only ever delivers it on the main
    /// thread, so `assumeIsolated` bridges back safely.
    public nonisolated func popoverDidClose(_ notification: Notification) {
        let closed = (notification.object as AnyObject?).map(ObjectIdentifier.init)
        MainActor.assumeIsolated {
            // A popover `close()` already let go of finishes closing after a
            // newer `show` may have put another one up; that one stays tracked.
            if let popover, closed == ObjectIdentifier(popover) {
                self.popover = nil
            }
            onClose?()
        }
    }
}

/// First responder for a popover whose content offers nothing else: it has no
/// size, and stays out of the key-view loop so Tab and AppKit's own choice of
/// first responder both pass over it.
private final class KeyboardHolderView: NSView {
    nonisolated override var acceptsFirstResponder: Bool { true }
    nonisolated override var canBecomeKeyView: Bool { false }
}
