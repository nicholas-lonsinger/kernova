import AppKit

extension NSStatusItem {
    /// Whether the item's button is showing on a screen right now.
    ///
    /// The button's window outlives macOS dropping the item from a crowded menu
    /// bar, and keeps a frame inside its screen while a full-screen window has the
    /// menu bar hidden, so its existence and its frame prove nothing: only a visible
    /// window landing on a display while the menu bar is showing does
    /// (`NSMenu.menuBarVisible()`). Paired with ``isVisible``, which reports the
    /// app's own preference rather than anything about the screen.
    @MainActor var isButtonOnScreen: Bool {
        guard NSMenu.menuBarVisible(), let window = button?.window, window.isVisible else { return false }
        return NSScreen.screens.contains { $0.frame.intersects(window.frame) }
    }
}
