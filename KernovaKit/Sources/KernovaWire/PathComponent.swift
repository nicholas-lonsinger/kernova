/// The protocol's one rule for a name that lands on a file system: an offered FILE or FOLDER item's
/// `Representation.name`, a FILE_OR_FOLDER container's root entry name, and every container entry's name below the
/// root. A value is a name that keeps it.
public struct PathComponent: Hashable, Sendable {
    /// The longest name the protocol carries, in bytes: POSIX's `NAME_MAX`. It is the protocol's limit, not every
    /// file system's: APFS holds longer names.
    public static let maxByteCount = 255

    /// The name's bytes.
    public let bytes: [UInt8]

    /// `name`, when it keeps the rule (``isValid(_:)``).
    public init?(_ name: some Collection<UInt8>) {
        guard Self.isValid(name) else { return nil }
        bytes = Array(name)
    }

    private init(unchecked name: String) {
        bytes = Array(name.utf8)
    }

    /// The name an item is carried under: its own `name` when that keeps the rule, and otherwise `Untitled` with
    /// `filenameExtension`, the one its platform gives the item's type, or `Untitled` alone when it gives none.
    public static func item(named name: String, untitledExtension filenameExtension: String?) -> PathComponent {
        if let named = PathComponent(Array(name.utf8)) { return named }
        if let filenameExtension, let untitled = PathComponent(Array("Untitled.\(filenameExtension)".utf8)) {
            return untitled
        }
        return PathComponent(unchecked: "Untitled")
    }

    /// Whether `name` is one path component a POSIX file system takes as it is: non-empty, at most
    /// ``maxByteCount`` bytes, and one entry's name (``namesOneEntry(_:)``).
    public static func isValid(_ name: some Collection<UInt8>) -> Bool {
        name.count <= maxByteCount && namesOneEntry(name)
    }

    /// Whether `name` names one entry of a directory, at any length: non-empty, neither `.` nor `..`, and holding
    /// no `/` or NUL.
    public static func namesOneEntry(_ name: some Collection<UInt8>) -> Bool {
        guard !name.isEmpty, !name.elementsEqual([0x2E]), !name.elementsEqual([0x2E, 0x2E]) else { return false }
        return !name.contains(0x2F) && !name.contains(0)
    }
}
