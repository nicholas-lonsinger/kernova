#if os(Linux)
import KernovaDBus

/// The desktop's file manager, as `org.freedesktop.FileManager1` reaches it on a session bus
/// (https://wiki.freedesktop.org/Specifications/file-manager-interface/): whichever file manager owns the
/// name, or the bus starts for it.
public struct FileManager1: Sendable {
    /// `org.freedesktop.FileManager1`, the bus name and the interface.
    public static let name = "org.freedesktop.FileManager1"
    /// `/org/freedesktop/FileManager1`.
    public static let path: DBusObjectPath = "/org/freedesktop/FileManager1"

    private let connection: DBusBusConnection

    /// The file manager as reached over `connection`.
    public init(connection: DBusBusConnection) {
        self.connection = connection
    }

    /// Shows the items at the absolute paths `paths`, each selected in its folder, with no startup notification.
    public func showItems(_ paths: [String]) throws(DBusServiceError) {
        _ = try connection.callMethod(
            destination: Self.name, path: Self.path, interface: Self.name, member: "ShowItems",
            body: [.array(elementType: .string, paths.map { .string(Self.fileURI($0)) }), .string("")],
            expecting: "")
    }

    /// The `file` URI of the absolute path `path` (RFC 8089): each of its UTF-8 bytes but `/` and RFC 3986's
    /// unreserved characters percent-encoded.
    static func fileURI(_ path: String) -> String {
        let digits = Array("0123456789ABCDEF".unicodeScalars)
        var uri = "file://"
        for byte in path.utf8 {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"),
                UInt8(ascii: "~"), UInt8(ascii: "/"):
                uri.unicodeScalars.append(Unicode.Scalar(byte))
            default:
                uri.unicodeScalars.append(contentsOf: ["%", digits[Int(byte >> 4)], digits[Int(byte & 0xF)]])
            }
        }
        return uri
    }
}
#endif
