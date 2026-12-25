import AppKit
import KernovaCore

/// Kernova's `NSApplication`: takes the reserved shortcuts the menu bar shows
/// before any window sees them (``ReservedShortcutCatcher``), and hands a
/// `terminate:` to the quit's owner (``AppTerminationController``).
///
/// The composition root makes it the shared application by calling
/// `KernovaApplication.shared` before anything else touches `NSApp`.
@objc(KernovaApplication)
public final class KernovaApplication: NSApplication {
    private let reservedShortcuts = ReservedShortcutCatcher()

    override public func sendEvent(_ event: NSEvent) {
        if reservedShortcuts.catches(event, in: mainMenu) { return }
        super.sendEvent(event)
    }

    override public func terminate(_ sender: Any?) {
        // With the save pass over, this is AppKit's call finishing a quit
        // Apple Event's termination.
        guard let owner = (delegate as? AppDelegate)?.termination, !owner.isLeaving else {
            super.terminate(sender)
            return
        }
        owner.quit(.quitCommand)
    }

    /// The owner's own `terminate:`, which AppKit gets.
    func beginTermination() {
        super.terminate(nil)
    }
}
