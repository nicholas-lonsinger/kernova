#if canImport(Darwin) || os(Linux)
import Foundation
@testable import KernovaX11Clipboard
import Testing

/// ``X11FileList`` reading the paths a copy's `text/uri-list` names. The expected paths come from outside the parser:
/// the names a GTK 4 window copied as a file list on Ubuntu 26.04.1 and Fedora 45, with the list's bytes as Mutter gave
/// them to an X11 client (#2264, "What a file copy offers"), and paths worked by hand from GLib 2.88.0's
/// `g_uri_list_extract_uris` and `g_filename_from_uri` (`glib/gconvert.c:1787-1832, 1591-1717`) and its local VFS
/// (`gio/glocalvfs.c:92-108`).
@Suite("X11 file list")
struct X11FileListTests {
    @Test("A list GTK wrote names the files it copied, and a URI of another scheme as elsewhere")
    func readsGTKList() {
        let list = Data(
            """
            file:///home/pbear/spike/src/a.txt\r
            file:///home/pbear/spike/src/b%20%C3%A9.txt\r
            file:///home/pbear/spike/src/dir\r
            file:///home/pbear/spike/src/locked.txt\r
            sftp://example.invalid/x\r

            """.utf8)
        #expect(
            X11FileList.entries(list) == [
                .path(Array("/home/pbear/spike/src/a.txt".utf8)),
                .path(Array("/home/pbear/spike/src/b é.txt".utf8)),
                .path(Array("/home/pbear/spike/src/dir".utf8)),
                .path(Array("/home/pbear/spike/src/locked.txt".utf8)),
                .elsewhere("sftp://example.invalid/x"),
            ])
    }

    @Test("Each URI is read as GLib reads it", arguments: Self.vectors)
    func readsAsGLib(_ vector: Vector) {
        #expect(X11FileList.entries(Data(vector.list)) == vector.entries)
    }

    struct Vector: Sendable, CustomTestStringConvertible {
        let list: [UInt8]
        let entries: [X11FileList.Entry]
        var testDescription: String { String(decoding: list, as: UTF8.self) }

        init(_ list: String, _ entries: [X11FileList.Entry]) {
            self.list = Array(list.utf8)
            self.entries = entries
        }

        init(_ list: String, path: [UInt8]) {
            self.init(list, [.path(path)])
        }

        init(_ list: String, path: String) {
            self.init(list, path: Array(path.utf8))
        }
    }

    static let vectors: [Vector] = [
        // A `+` is a byte of the name: GLib leaves it unescaped in a path.
        Vector("file:///tmp/a+b%20c.txt\r\n", path: "/tmp/a+b c.txt"),
        Vector("file:///tmp/100%25.txt\r\n", path: "/tmp/100%.txt"),
        Vector("file:///tmp/q%3F%23.txt\r\n", path: "/tmp/q?#.txt"),
        Vector("file:///tmp/%c3%a9\r\n", path: "/tmp/é"),
        Vector("file:///tmp/%E9.txt\r\n", path: Array("/tmp/".utf8) + [0xE9] + Array(".txt".utf8)),
        Vector("file:///tmp/line%0Abreak\r\n", path: "/tmp/line\nbreak"),
        Vector("file:///tmp/ü\r\n", path: "/tmp/ü"),
        // A query, then a fragment, ends the path.
        Vector("file:///tmp/x?query#fragment\r\n", path: "/tmp/x"),
        Vector("file:///tmp/y#fragment\r\n", path: "/tmp/y"),
        // The scheme in any case, with no host, with `localhost`, and with another host, which GIO does not read.
        Vector("FILE:/tmp/z\r\n", path: "/tmp/z"),
        Vector("file://localhost/tmp/l\r\n", path: "/tmp/l"),
        Vector("file://host.example/tmp/h\r\n", path: "/tmp/h"),
        Vector("file://host.example\r\n", [.unreadableFile("file://host.example")]),
        // An escape of `/` or NUL, one cut short, and one that is not hex.
        Vector("file:///tmp/%2Fslash\r\n", [.unreadableFile("file:///tmp/%2Fslash")]),
        Vector("file:///tmp/nul%00\r\n", [.unreadableFile("file:///tmp/nul%00")]),
        Vector("file:///tmp/cut%4\r\n", [.unreadableFile("file:///tmp/cut%4")]),
        Vector("file:///tmp/bad%zz\r\n", [.unreadableFile("file:///tmp/bad%zz")]),
        Vector(
            "http://example.com/a\r\ntrash:///old.txt\r\n",
            [.elsewhere("http://example.com/a"), .elsewhere("trash:///old.txt")]),
        // A comment and an empty line are skipped, a line may end LF alone, whitespace either side goes, and a CR
        // ends the URI.
        Vector(
            "# a comment\r\n\r\nfile:///tmp/lf\n  file:///tmp/w \t\r\nfile:///tmp/cr\rjunk\n",
            [.path(Array("/tmp/lf".utf8)), .path(Array("/tmp/w".utf8)), .path(Array("/tmp/cr".utf8))]),
    ]
}
#endif
