#if canImport(Darwin) || os(Linux)
import Foundation
@testable import KernovaX11Clipboard
import Testing

/// ``X11FileList`` reading the paths a copy's `text/uri-list` names. The expected paths come from outside the parser:
/// the names a GTK 4 window copied as a file list on Ubuntu 26.04.1 and Fedora 45, with the list's bytes as Mutter gave
/// them to an X11 client (#2264, "What a file copy offers"), and paths worked by hand from GLib 2.88.0's
/// `g_uri_list_extract_uris` and `g_filename_from_uri` (`glib/gconvert.c:1787-1832, 1591-1717`). Which URIs are links
/// comes from GTK 4.22.4's `file_force_uri_schemas` (`gdk/gdkcontentserializer.c:821-847`), matched in any case as
/// RFC 3986 §3.1 has schemes.
@Suite("X11 file list")
struct X11FileListTests {
    @Test("A list GTK wrote names the files it copied, and one with no local path as lost")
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
                .lost("sftp://example.invalid/x"),
            ])
    }

    /// The list the agent publishes for the host's files is read back, through the reader the GLib vectors below pin,
    /// as the paths it names: every byte but `/` in a name, one at a time, and a name that is not UTF-8.
    @Test("A list this side writes names every path it was given, whatever bytes their names hold")
    func writesListGLibReads() {
        let names: [[UInt8]] =
            (UInt8(1)...UInt8(255)).filter { $0 != UInt8(ascii: "/") }.map {
                [UInt8(ascii: "a"), $0, UInt8(ascii: "b")]
            }
            + [[0xC3, 0x28, 0xFF, 0x80]]
        let paths = names.map { Array("/run/user/1000/kernova-agent/clipboard/1/mount/0a/0/".utf8) + $0 }
        #expect(X11FileList.entries(X11FileList.list(naming: paths)) == paths.map { .path($0) })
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
        // The scheme in any case, with no host, with `localhost`, and with another host, whose path GLib gives.
        Vector("FILE:/tmp/z\r\n", path: "/tmp/z"),
        Vector("file://localhost/tmp/l\r\n", path: "/tmp/l"),
        Vector("file://host.example/tmp/h\r\n", path: "/tmp/h"),
        Vector("file://host.example\r\n", [.lost("file://host.example")]),
        // An escape of `/` or NUL, one cut short, and one that is not hex.
        Vector("file:///tmp/%2Fslash\r\n", [.lost("file:///tmp/%2Fslash")]),
        Vector("file:///tmp/nul%00\r\n", [.lost("file:///tmp/nul%00")]),
        Vector("file:///tmp/cut%4\r\n", [.lost("file:///tmp/cut%4")]),
        Vector("file:///tmp/bad%zz\r\n", [.lost("file:///tmp/bad%zz")]),
        // A file GTK has no local path for — one in Files' Trash or Recent view, or in a GVfs location with no FUSE
        // mount — is lost; `content`, `http` and `https` URIs, in any case, are links.
        Vector("trash:///old.txt\r\n", [.lost("trash:///old.txt")]),
        // GVfs names a Recent item by the SHA-256 of its URI, here `file:///tmp/r.txt`'s
        // (`daemon/gvfsbackendrecent.c`).
        Vector(
            "recent:///c13e80d3877c169a226cfa3583644e1433b3b535351a05380df2b54ecef9916b\r\n",
            [.lost("recent:///c13e80d3877c169a226cfa3583644e1433b3b535351a05380df2b54ecef9916b")]),
        Vector("smb://server/share/s.txt\r\n", [.lost("smb://server/share/s.txt")]),
        Vector(
            "http://example.com/a\r\nHTTPS://example.com/b\r\ncontent://media/1\r\n",
            [.link("http://example.com/a"), .link("HTTPS://example.com/b"), .link("content://media/1")]),
        // A scheme that only begins with a link's is not one.
        Vector("https+x://example.com/c\r\nhttpx:d\r\n", [.lost("https+x://example.com/c"), .lost("httpx:d")]),
        // A comment and an empty line are skipped, a line may end LF alone, whitespace either side goes, and a CR
        // ends the URI.
        Vector(
            "# a comment\r\n\r\nfile:///tmp/lf\n  file:///tmp/w \t\r\nfile:///tmp/cr\rjunk\n",
            [.path(Array("/tmp/lf".utf8)), .path(Array("/tmp/w".utf8)), .path(Array("/tmp/cr".utf8))]),
    ]
}
#endif
