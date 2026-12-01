import Foundation

/// Whether a guest runs its Kernova agents: what a session knows of it as the
/// session begins, and what a state saved from the session records for the
/// one that resumes it (``SavedStateAttribute``).
package enum GuestAgentRunState: String, Sendable, CaseIterable {
    /// They run: a cold boot starts them with the guest, and a resumed guest
    /// had one connected, or relaunching into an update, as its state was
    /// saved.
    case running
    /// None was connected as the resumed state was saved — a guest at its
    /// login window with only session agents installed, say — so none comes
    /// back with it.
    case notRunning
    /// The guest runs no Kernova agent: macOS Recovery, or the macOS
    /// installer.
    case unavailable

    private static let attribute = SavedStateAttribute(name: "app.kernova.guest-agents")

    /// Records this state on the saved state at `url`.
    ///
    /// - Throws: a `POSIXError` when the attribute can't be written.
    func record(at url: URL) throws {
        try Self.attribute.record(rawValue, at: url)
    }

    /// The state recorded on the saved state at `url`: ``running``, as a cold
    /// boot's, when it carries none.
    package init(recordedAt url: URL) {
        self = Self.attribute.read(at: url).flatMap(Self.init(rawValue:)) ?? .running
    }
}
