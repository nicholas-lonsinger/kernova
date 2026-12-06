import Testing

@testable import KernovaLinuxAgent

/// The download directory as xdg-user-dirs documents it: user-dirs.dirs(5), `xdg-user-dir`(1), and the reference
/// lookup in xdg-user-dirs' `xdg-user-dir-lookup.c`.
@Suite("XDG user directories")
struct XDGDirectoriesTests {
    private static let home = "/home/pbear"

    /// One part of a line: its text, and what it contributes to the value, or nil when no line holding it sets
    /// the directory.
    private typealias Part = (text: String, value: String?)

    @Test("A line sets the download directory exactly when it has user-dirs.dirs' form, to its value unescaped")
    func everyLineShape() {
        let lead: [Part] = [("", ""), (" \t", "")]
        let key: [Part] = [
            ("XDG_DOWNLOAD_DIR", ""), ("XDG_DESKTOP_DIR", nil), ("XDG_DOWNLOADS_DIR", nil), ("xdg_download_dir", nil),
            ("# XDG_DOWNLOAD_DIR", nil), ("XDG_DOWNLOAD", nil),
        ]
        let blank: [Part] = [("", ""), (" \t", "")]
        let equals: [Part] = [("=", ""), (":", nil), ("", nil)]
        let open: [Part] = [("\"", ""), ("'", nil), ("", nil)]
        let prefix: [Part] = [
            ("$HOME/", Self.home + "/"), ("/", "/"), ("$HOME", nil), ("~/", nil), ("${HOME}/", nil), ("Downloads", nil),
        ]
        // A backslash takes the byte after it as it is, as the shell xdg-user-dirs-update escapes `$`, `"`, `` ` ``
        // and `\` for reads it.
        let body: [Part] = [
            ("Downloads", "Downloads"), ("", ""), ("My Files/Downloads", "My Files/Downloads"),
            ("T\u{E9}l\u{E9}chargements", "T\u{E9}l\u{E9}chargements"), (#"a\"b"#, #"a"b"#), (#"a\\b"#, #"a\b"#),
            (#"\$x"#, "$x"), (#"a\`b"#, "a`b"),
        ]
        let close: [Part] = [("\"", ""), ("\" # moved", ""), ("\"\r", ""), ("", nil), ("\\", nil)]

        var lines: [[Part]] = [[]]
        for options in [lead, key, blank, equals, blank, open, prefix, body, close] {
            lines = lines.flatMap { line in options.map { line + [$0] } }
        }

        var mismatches: [String] = []
        for parts in lines {
            let line = parts.map(\.text).joined()
            let expected = parts.reduce(String?("")) { value, part in
                value.flatMap { value in part.value.map { value + $0 } }
            }
            let read = XDGDirectories.userDirectory("DOWNLOAD", in: Array((line + "\n").utf8), home: Self.home)
            if read != expected { mismatches.append("\(line.debugDescription): \(String(describing: read))") }
        }
        #expect(mismatches.isEmpty, "\(mismatches.count) lines read wrong, first \(mismatches.prefix(5))")
    }

    @Test("Across lines, the last that sets the directory wins, and one whose quote is left open unsets it")
    func lastLineWins() {
        func read(_ lines: [String]) -> String? {
            XDGDirectories.userDirectory("DOWNLOAD", in: Array(lines.joined(separator: "\n").utf8), home: Self.home)
        }
        // The file xdg-user-dirs-update writes, its comment lines naming the form.
        let written = [
            "# This file is written by xdg-user-dirs-update",
            "# Format is XDG_xxx_DIR=\"$HOME/yyy\", where yyy is a shell-escaped",
            "# homedir-relative path, or XDG_xxx_DIR=\"/yyy\", where /yyy is an",
            "# absolute path. No other format is supported.",
            "#",
            "XDG_DESKTOP_DIR=\"$HOME/Desktop\"",
            "XDG_DOWNLOAD_DIR=\"$HOME/Downloads\"",
            "XDG_TEMPLATES_DIR=\"$HOME/Templates\"",
            "",
        ]
        #expect(read(written) == "/home/pbear/Downloads")
        #expect(read(written + ["XDG_DOWNLOAD_DIR=\"/data/Downloads\""]) == "/data/Downloads")
        #expect(read(written + ["XDG_DOWNLOAD_DIR=$HOME/Elsewhere"]) == "/home/pbear/Downloads")
        #expect(read(written + ["XDG_DOWNLOAD_DIR=\"$HOME/Elsewhere"]) == nil)
        #expect(read(["XDG_DESKTOP_DIR=\"$HOME/Desktop\""]) == nil)
    }

    @Test("The directory is read from the configuration home's user-dirs.dirs, and is the home where none is set")
    func downloadFallsBackToHome() {
        let set = Array("XDG_DOWNLOAD_DIR=\"$HOME/Downloads\"\n".utf8)
        let unset = Array("XDG_DESKTOP_DIR=\"$HOME/Desktop\"\n".utf8)
        func download(_ environment: [String: String], files: [String: [UInt8]]) -> String? {
            XDGDirectories.download(environment: environment) { files[$0] }
        }
        let home = ["HOME": Self.home]
        #expect(download(home, files: ["/home/pbear/.config/user-dirs.dirs": set]) == "/home/pbear/Downloads")
        #expect(download(home, files: ["/home/pbear/.config/user-dirs.dirs": unset]) == "/home/pbear")
        #expect(download(home, files: [:]) == "/home/pbear")
        let configured = home.merging(["XDG_CONFIG_HOME": "/home/pbear/dotfiles"]) { $1 }
        #expect(download(configured, files: ["/home/pbear/dotfiles/user-dirs.dirs": set]) == "/home/pbear/Downloads")
        #expect(download(configured, files: ["/home/pbear/.config/user-dirs.dirs": set]) == "/home/pbear")
        #expect(download([:], files: ["/home/pbear/.config/user-dirs.dirs": set]) == nil)
        #expect(download(["HOME": "pbear"], files: [:]) == nil)
    }
}
