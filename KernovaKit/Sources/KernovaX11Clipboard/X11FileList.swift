#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// A copy's `text/uri-list` (RFC 2483 §5), read as GLib reads it for every GNOME application that pastes one: its
/// lines by `g_uri_list_extract_uris`, and a `file:` URI's path as `g_filename_from_uri` unescapes it, whatever host
/// the URI names (GLib 2.88.0 `glib/gconvert.c:1591-1717, 1787-1832`).
///
/// GTK writes each file of a list as a `file:` URI of its local path, and a file with none as its own URI, except
/// that `content`, `http` and `https` URIs are always written as they are (`file_force_uri_schemas`,
/// `gdk/gdkcontentserializer.c:821-847`, GTK 4.22.4). A GVfs location has a local path only through the FUSE mount
/// of a user-visible backend, which Files' Trash (`trash:`) and Recent (`recent:`) views are not (GVfs
/// `daemon/mount.c`, `daemon/gvfsbackendtrash.c`, `daemon/gvfsbackendrecent.c`).
enum X11FileList {
    /// One URI of the list.
    enum Entry: Equatable, Sendable {
        /// A `file:` URI, naming the absolute path `path`.
        case path([UInt8])
        /// A file no path can be read from: a `file:` URI whose escape is cut short, not hex, or of NUL or `/`, or
        /// with no path after its host; or a URI of any scheme but `file` and a link's.
        case lost(String)
        /// A `content`, `http` or `https` URI: a link, not a file.
        case link(String)

        /// Whether it names a file, whether or not one this side can read.
        var isFile: Bool {
            if case .link = self { false } else { true }
        }
    }

    /// The list naming `paths`, absolute paths, as GTK writes a copy's: each a `file:` URI of its path, every byte
    /// but `/` and RFC 3986's unreserved characters percent-encoded, and each line ended by CRLF.
    static func list(naming paths: [[UInt8]]) -> Data {
        var list = Data()
        for path in paths {
            list += Array("file://".utf8)
            for byte in path {
                if byte == slash || isUnreserved(byte) {
                    list.append(byte)
                } else {
                    let hex = Array("0123456789ABCDEF".utf8)
                    list += [UInt8(ascii: "%"), hex[Int(byte >> 4)], hex[Int(byte & 0x0F)]]
                }
            }
            list += [carriageReturn, lineFeed]
        }
        return list
    }

    private static func isUnreserved(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E: true
        default: false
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
        // A scheme is matched in any case (RFC 3986 §3.1).
        if let schemeEnd = uri.firstIndex(of: colon), linkSchemes.contains(uri[..<schemeEnd].map(asciiLowercase)) {
            return .link(text)
        }
        guard uri.count >= filePrefix.count, zip(uri, filePrefix).allSatisfy({ asciiLowercase($0) == $1 }) else {
            return .lost(text)
        }
        // The path runs from the `/` after `file:` to a query or a fragment.
        var rest = uri[(filePrefix.count - 1)...].prefix { $0 != question && $0 != hash }
        if rest.starts(with: [slash, slash, slash]) {
            rest = rest.dropFirst(2)
        } else if rest.starts(with: [slash, slash]) {
            guard let path = rest.dropFirst(2).firstIndex(of: slash) else { return .lost(text) }
            rest = rest[path...]
        }
        guard let path = percentDecoded(rest) else { return .lost(text) }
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
    private static let linkSchemes = [Array("content".utf8), Array("http".utf8), Array("https".utf8)]
    private static let colon = UInt8(ascii: ":")
    private static let lineFeed = UInt8(ascii: "\n")
    private static let carriageReturn = UInt8(ascii: "\r")
    private static let hash = UInt8(ascii: "#")
    private static let question = UInt8(ascii: "?")
    private static let percent = UInt8(ascii: "%")
    private static let slash = UInt8(ascii: "/")
}
#endif
