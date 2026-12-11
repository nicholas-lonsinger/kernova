#if os(Linux)
@testable import KernovaDBus

// What a bus's other end sends, which the agent, a client, never builds.

extension DBusMessage {
    /// A signal from `path`.
    static func signal(
        path: DBusObjectPath, interface: String, member: String, body: [DBusValue] = []
    ) -> DBusMessage {
        var header = DBusMessageHeader(kind: .signal)
        header.path = path
        header.interface = interface
        header.member = member
        return DBusMessage(header: header, body: body)
    }

    /// The method return answering `call`.
    static func methodReturn(replyingTo call: DBusReceivedMessage, body: [DBusValue] = []) -> DBusMessage {
        var header = DBusMessageHeader(kind: .methodReturn)
        header.replySerial = call.serial
        header.destination = call.header.sender
        return DBusMessage(header: header, body: body)
    }
}

extension DBusValue {
    /// An array of dict entries: a D-Bus dictionary.
    static func dictionary(key: DBusType, value: DBusType, _ entries: [(DBusValue, DBusValue)]) -> DBusValue {
        .array(
            elementType: .dictEntry(key: key, value: value),
            entries.map { .dictEntry(key: $0.0, value: $0.1) })
    }
}

extension DBusObjectPath {
    /// `/`.
    static let root: DBusObjectPath = "/"
}
#endif
