#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// The user's freedesktop.org directories, from the environment and the files it names.
enum XDGDirectories {
    /// `${XDG_CONFIG_HOME:-$HOME/.config}`; nil with neither set.
    static func configHome(environment: [String: String]) -> String? {
        baseDirectory("XDG_CONFIG_HOME", underHome: ".config", environment)
    }

    /// `${XDG_CACHE_HOME:-$HOME/.cache}`; nil with neither set.
    static func cacheHome(environment: [String: String]) -> String? {
        baseDirectory("XDG_CACHE_HOME", underHome: ".cache", environment)
    }

    /// `XDG_RUNTIME_DIR`; nil when it is unset or relative, which the XDG Base Directory specification says to
    /// ignore.
    static func runtimeDirectory(environment: [String: String]) -> String? {
        environment["XDG_RUNTIME_DIR"].flatMap { $0.hasPrefix("/") ? $0 : nil }
    }

    /// The base directory `variable` names, or else `name` in the home directory; nil with neither set. A relative
    /// value of either is ignored, as the XDG Base Directory specification says.
    private static func baseDirectory(
        _ variable: String, underHome name: String, _ environment: [String: String]
    ) -> String? {
        if let directory = environment[variable], directory.hasPrefix("/") { return directory }
        guard let home = environment["HOME"], home.hasPrefix("/") else { return nil }
        return home + "/" + name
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
