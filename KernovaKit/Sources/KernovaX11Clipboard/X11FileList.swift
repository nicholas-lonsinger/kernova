#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// A copy's `text/uri-list` (RFC 2483 §5), read as GLib reads it for every GNOME application that pastes one: its
/// lines by `g_uri_list_extract_uris`, and a `file:` URI's path by `g_filename_from_uri` with no host asked for, as
/// GIO's local files are made (GLib 2.88.0 `glib/gconvert.c:1591-1717, 1787-1832`, `gio/glocalvfs.c:92-108`).
enum X11FileList {
    /// One URI of the list.
    enum Entry: Equatable, Sendable {
        /// A `file:` URI, naming the absolute path `path`.
        case path([UInt8])
        /// A `file:` URI no path can be read from: an escape that is cut short, not hex, or of NUL or `/`, or no path
        /// after its host.
        case unreadableFile(String)
        /// A URI of another scheme.
        case elsewhere(String)

        /// Whether it is a `file:` URI.
        var isFile: Bool {
            if case .elsewhere = self { false } else { true }
        }
    }

    /// The URIs `list` holds, in its order. A line is a URI unless it begins with `#`: past the ASCII whitespace that
    /// leads it, up to a CR or the line's end, less the whitespace that trails it; an empty one is skipped.
    static func entries(_ list: Data) -> [Entry] {
        list.split(separator: lineFeed, omittingEmptySubsequences: false).compactMap { line in
            guard line.first != hash else { return nil }
            var uri = Array(line.drop(while: isWhitespace).prefix { $0 != carriageReturn })
            while let last = uri.last, isWhitespace(last) { uri.removeLast() }
            return uri.isEmpty ? nil : entry(uri)
        }
    }

    /// The entry the URI `uri` is.
    private static func entry(_ uri: [UInt8]) -> Entry {
        let text = String(decoding: uri, as: UTF8.self)
        guard uri.count >= filePrefix.count, zip(uri, filePrefix).allSatisfy({ asciiLowercase($0) == $1 }) else {
            return .elsewhere(text)
        }
        // The path runs from the `/` after `file:` to a query or a fragment.
        var rest = uri[(filePrefix.count - 1)...].prefix { $0 != question && $0 != hash }
        if rest.starts(with: [slash, slash, slash]) {
            rest = rest.dropFirst(2)
        } else if rest.starts(with: [slash, slash]) {
            // A host is not read: GIO makes a local file of the path whatever host the URI names.
            guard let path = rest.dropFirst(2).firstIndex(of: slash) else { return .unreadableFile(text) }
            rest = rest[path...]
        }
        guard let path = percentDecoded(rest) else { return .unreadableFile(text) }
        return .path(path)
    }

    /// `escaped` with each `%XX` its byte; nil when an escape is cut short or not hex, or is of NUL or `/`, or a byte
    /// is NUL.
    private static func percentDecoded(_ escaped: ArraySlice<UInt8>) -> [UInt8]? {
        var decoded: [UInt8] = []
        decoded.reserveCapacity(escaped.count)
        var index = escaped.startIndex
        while index < escaped.endIndex {
            let byte = escaped[index]
            guard byte == percent else {
                guard byte != 0 else { return nil }
                decoded.append(byte)
                index += 1
                continue
            }
            guard escaped.endIndex - index >= 3, let high = hexValue(escaped[index + 1]),
                let low = hexValue(escaped[index + 2])
            else { return nil }
            let value = high << 4 | low
            guard value != 0, value != slash else { return nil }
            decoded.append(value)
            index += 3
        }
        return decoded
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    /// GLib's `g_ascii_isspace`.
    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (0x09...0x0D).contains(byte)
    }

    private static func asciiLowercase(_ byte: UInt8) -> UInt8 {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 0x20 : byte
    }

    private static let filePrefix = Array("file:/".utf8)
    private static let lineFeed = UInt8(ascii: "\n")
    private static let carriageReturn = UInt8(ascii: "\r")
    private static let hash = UInt8(ascii: "#")
    private static let question = UInt8(ascii: "?")
    private static let percent = UInt8(ascii: "%")
    private static let slash = UInt8(ascii: "/")
}
#endif
