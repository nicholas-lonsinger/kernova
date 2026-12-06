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

    /// Shows the folder holding the item at the absolute path `path`, with the item selected (`ShowItems`).
    public func showItem(_ path: String) throws(DBusServiceError) {
        try show("ShowItems", path)
    }

    /// Shows the contents of the folder at the absolute path `path` (`ShowFolders`).
    public func showFolder(_ path: String) throws(DBusServiceError) {
        try show("ShowFolders", path)
    }

    /// Calls `member` with `path`'s URI as its one URI and no startup notification. The specification leaves a
    /// call carrying several URIs to the file manager, and Nautilus opens a window or a tab for each.
    private func show(_ member: String, _ path: String) throws(DBusServiceError) {
        _ = try connection.callMethod(
            destination: Self.name, path: Self.path, interface: Self.name, member: member,
            body: [.array(elementType: .string, [.string(Self.fileURI(path))]), .string("")], expecting: "")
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
