import KernovaLogging

/// Something Kernova tells the user and asks nothing about, which the log holds
/// as well as the screen: ``raise(title:message:)``, the only way to make one,
/// writes it.
package struct RaisedMessage: Sendable {
    package let title: String
    package let message: String

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "RaisedMessage")

    private init(title: String, message: String) {
        self.title = title
        self.message = message
    }

    /// Logs `title` and `message` and answers the message they make.
    @discardableResult
    package static func raise(title: String, message: String) -> RaisedMessage {
        logger.log(.notice, "\(title, privacy: .public): \(message, privacy: .public)")
        return RaisedMessage(title: title, message: message)
    }

    /// This message saying `message` by the time it is shown; the log holds it
    /// as it was raised.
    package func saying(_ message: String) -> RaisedMessage {
        RaisedMessage(title: title, message: message)
    }
}
