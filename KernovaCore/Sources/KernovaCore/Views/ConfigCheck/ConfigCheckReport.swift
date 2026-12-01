import Foundation
import KernovaCommandModel

/// What the config check window says about the files a check found it
/// cannot read.
package struct ConfigCheckReport: Equatable {
    package let files: [UnreadableConfigFile]
    /// The bundles Kernova has not read yet, which the check did not read.
    package let beingRead: [URL]
    /// The folder each file's path is written relative to; a file outside it
    /// is written in full.
    let libraryDirectory: URL?

    package init(files: [UnreadableConfigFile], beingRead: [URL] = [], libraryDirectory: URL?) {
        self.files = files
        self.beingRead = beingRead
        self.libraryDirectory = libraryDirectory
    }

    /// Whether the report names nothing: every file read.
    package var namesNothing: Bool { files.isEmpty && beingRead.isEmpty }

    /// How many files Use Defaults rewrites.
    package var repairableCount: Int { files.filter(\.isRepairable).count }

    package var header: String {
        switch (files.count, beingRead.count) {
        case (0, 0): "Kernova read every config file."
        case (0, 1): "Kernova hasn\u{2019}t finished reading 1 bundle, and read every other config file."
        case (0, let reading):
            "Kernova hasn\u{2019}t finished reading \(reading) bundles, and read every other config file."
        case (1, _): "Kernova can\u{2019}t read 1 config file."
        case (let count, _): "Kernova can\u{2019}t read \(count) config files."
        }
    }

    /// One entry per file — its owner, its path, then a line per problem —
    /// with a blank line between entries, then the bundles Kernova hasn't
    /// finished reading, which the check did not look at.
    package var body: String {
        let entries = files.map { file in
            ([file.owner.title, "  " + relativePath(of: file.url)]
                + file.problems.map { "  " + $0.reportLine(fileName: file.fileName) })
                .joined(separator: "\n")
        }
        guard !beingRead.isEmpty else { return entries.joined(separator: "\n\n") }
        let reading =
            (["Not checked \u{2014} Kernova hasn\u{2019}t finished reading these bundles:"]
            + beingRead.map { "  " + relativePath(of: $0) }).joined(separator: "\n")
        return (entries + [reading]).joined(separator: "\n\n")
    }

    /// What Use Defaults does, `nil` when there is nothing it can rewrite.
    package var footer: String? {
        switch repairableCount {
        case 0:
            nil
        case 1:
            "Use Defaults rewrites the repairable file with these defaults; the original moves to the Trash."
        case let count:
            "Use Defaults rewrites the \(count) repairable files with these defaults; each original moves to the Trash."
        }
    }

    /// `url`'s path under ``libraryDirectory``, or in full when it is not under it.
    func relativePath(of url: URL) -> String {
        let path = FileIdentity.spelling(url)
        guard let libraryDirectory else { return path }
        let base = FileIdentity.spelling(libraryDirectory) + "/"
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
    }

    /// What Show in Finder selects: each file, or the folder a missing file
    /// would be in, and each bundle not read yet.
    package var revealedURLs: [URL] {
        files.map { file in
            file.problems.contains { $0.issue == .fileMissing }
                ? file.url.deletingLastPathComponent() : file.url
        } + beingRead
    }
}
