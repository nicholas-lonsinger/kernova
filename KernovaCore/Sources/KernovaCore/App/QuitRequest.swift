/// What a quit asks of the app, by who is asking.
package enum QuitRequest: Equatable, CaseIterable, Sendable {
    /// ⌘Q, the Dock's Quit, and any in-process `terminate:` — closes only the
    /// GUI while *Continue running in the menu bar* is on.
    case quitCommand
    /// `kernova quit`, Shortcuts, ⌥⌘Q, the menu bar item's Quit, and every
    /// other sender's quit event.
    case fullQuit
    /// System Settings quitting the app after a TCC revocation: a full quit,
    /// with the app launched again after it.
    case privacyChange
    /// The last window closing, which holds only while the app is windowless
    /// and set to quit.
    case lastWindowClosed
}
