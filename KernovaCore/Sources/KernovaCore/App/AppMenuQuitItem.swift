import Foundation

/// One item in the app menu's quit section, as decided by
/// ``items(downgradesQuitToGUIClose:)``.
package struct AppMenuQuitItem: Equatable {
    /// What invoking the item does.
    package enum Action: Equatable {
        /// Sends `terminate:`, a ``QuitRequest/quitCommand``.
        case quitCommand
        /// Asks for a ``QuitRequest/fullQuit``, bypassing the
        /// keep-in-menu-bar downgrade.
        case fullQuit
    }

    package let title: String
    /// The key-equivalent character (always `"q"`; ⌘ is always part of the shortcut).
    package let keyEquivalent: String
    /// Whether Option joins Command: `false` = ⌘Q, `true` = ⌥⌘Q.
    package let usesOptionModifier: Bool
    package let action: Action

    /// Decides the app menu's quit-section items, so every state presents an
    /// honest command.
    ///
    /// A process whose ⌘Q would be downgraded to a GUI close gets the honest
    /// split — "Close All Windows" (⌘Q) plus the true "Quit Kernova" (⌥⌘Q);
    /// anywhere ⌘Q really quits, it is the single item that says so.
    package static func items(downgradesQuitToGUIClose: Bool) -> [AppMenuQuitItem] {
        if downgradesQuitToGUIClose {
            return [
                AppMenuQuitItem(
                    title: "Close All Windows", keyEquivalent: "q",
                    usesOptionModifier: false, action: .quitCommand),
                AppMenuQuitItem(
                    title: "Quit Kernova", keyEquivalent: "q",
                    usesOptionModifier: true, action: .fullQuit),
            ]
        }
        return [
            AppMenuQuitItem(
                title: "Quit Kernova", keyEquivalent: "q",
                usesOptionModifier: false, action: .quitCommand)
        ]
    }
}
