#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// The user's freedesktop.org directories, from the environment and the files it names.
enum XDGDirectories {
    /// `${XDG_CONFIG_HOME:-$HOME/.config}`; nil with neither set. A relative `XDG_CONFIG_HOME` is ignored, as
    /// the XDG Base Directory specification says.
    static func configHome(environment: [String: String]) -> String? {
        if let config = environment["XDG_CONFIG_HOME"], config.hasPrefix("/") { return config }
        guard let home = environment["HOME"], home.hasPrefix("/") else { return nil }
        return home + "/.config"
    }

    /// The download directory, as `xdg-user-dir DOWNLOAD` answers it: the `XDG_DOWNLOAD_DIR` that
    /// `user-dirs.dirs` in ``configHome(environment:)`` sets, and the home directory where it sets none or
    /// `read` cannot read it. Nil with no home directory.
    ///
    /// - Parameter read: The bytes of the file at a path, or nil when it cannot be read.
    static func download(
        environment: [String: String],
        read: (String) -> [UInt8]? = { path in
            FileManager.default.contents(atPath: path).map { [UInt8]($0) }
        }
    ) -> String? {
        guard let home = environment["HOME"], home.hasPrefix("/") else { return nil }
        let set = configHome(environment: environment).flatMap { read($0 + "/user-dirs.dirs") }.flatMap {
            userDirectory("DOWNLOAD", in: $0, home: home)
        }
        return set ?? home
    }

    /// The directory the `user-dirs.dirs` contents `file` set for `name`, such as `DOWNLOAD`, relative to `home`;
    /// nil when it sets none.
    ///
    /// Each line is read as xdg-user-dirs' own lookup reads it (`xdg_user_dir_lookup_with_fallback` in
    /// https://gitlab.freedesktop.org/xdg/xdg-user-dirs/-/blob/master/src/xdg-user-dir-lookup.c): blanks and
    /// tabs around the name and the `=`, then a value in double quotes of the form `"$HOME/Path"` or `"/Path"`
    /// (user-dirs.dirs(5)), a backslash taking the byte after it as it is. A later line overrides an earlier one,
    /// and one whose quotes are left open unsets the name.
    static func userDirectory(_ name: String, in file: [UInt8], home: String) -> String? {
        let key = Array("XDG_\(name)_DIR".utf8)
        let blanks: Set<UInt8> = [UInt8(ascii: " "), UInt8(ascii: "\t")]
        let quote = UInt8(ascii: "\"")
        let relative = Array("$HOME/".utf8)
        var directory: [UInt8]?
        for line in file.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            var rest = line.drop { blanks.contains($0) }
            guard rest.starts(with: key) else { continue }
            rest = rest.dropFirst(key.count).drop { blanks.contains($0) }
            guard rest.first == UInt8(ascii: "=") else { continue }
            rest = rest.dropFirst().drop { blanks.contains($0) }
            guard rest.first == quote else { continue }
            rest = rest.dropFirst()
            var value: [UInt8]
            if rest.starts(with: relative) {
                value = Array(home.utf8) + [UInt8(ascii: "/")]
                rest = rest.dropFirst(relative.count)
            } else if rest.first == UInt8(ascii: "/") {
                value = []
            } else {
                continue
            }
            directory = nil
            var closed = false
            while let byte = rest.popFirst() {
                if byte == quote {
                    closed = true
                    break
                }
                if byte == UInt8(ascii: "\\"), let escaped = rest.popFirst() {
                    value.append(escaped)
                } else {
                    value.append(byte)
                }
            }
            if closed { directory = value }
        }
        return directory.map { String(decoding: $0, as: UTF8.self) }
    }
}
