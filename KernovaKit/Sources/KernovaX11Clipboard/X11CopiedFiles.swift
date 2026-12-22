#if canImport(Darwin) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaClipboardItems
import KernovaFileTree
import KernovaWire

/// The files a copy's list names, as this side finds them when the copy is read: each a regular file or folder this
/// process can open, reached through every symlink in its path, or lost by its name. No file's bytes are read.
struct X11CopiedFiles: Sendable {
    /// A file or folder a pull reads.
    struct File: Sendable {
        /// The last component of the path the copy named.
        let name: String
        /// Where it is read from: that path with every symlink resolved.
        let url: URL
        let kind: ClipboardHeldFile.Kind
        /// Its type by its extension, an image's or none.
        let type: TypeDescriptor
    }

    private(set) var files: [File] = []
    /// The name of each file no pull can read: one the list names by no path (``X11FileList/Entry/lost(_:)``); a
    /// path that names nothing, or what is neither a regular file nor a folder, or what this process cannot open; or
    /// one that is not UTF-8, which the Mac cannot name ("APFS accepts only valid UTF-8 encoded filenames for
    /// creation", Apple's File System Guide FAQ).
    private(set) var lost: [String] = []

    /// A path a list names that a pull can read: a regular file or folder this process can open.
    struct Readable {
        /// The last component of the path as the list names it.
        let name: String
        /// The path with every symlink resolved.
        let path: String
        let status: FileStatus
        /// A regular file's type by its extension, an image's or none.
        let type: TypeDescriptor
    }

    /// The files `entries` name, synchronously: a `stat(2)` and an open of each, and a walk of each folder. A link
    /// is neither kept nor lost.
    init(_ entries: [X11FileList.Entry]) {
        let fileSystem = POSIXTreeFileSystem()
        for entry in entries {
            switch entry {
            case .path(let path):
                if let file = Self.file(at: path, fileSystem) {
                    files.append(file)
                } else {
                    lost.append(Self.lostName(of: entry))
                }
            case .lost:
                lost.append(Self.lostName(of: entry))
            case .link:
                continue
            }
        }
    }

    /// The name a file of `entry` no pull can read goes by.
    static func lostName(of entry: X11FileList.Entry) -> String {
        switch entry {
        case .path(let path):
            return String(decoding: lastComponent(of: path), as: UTF8.self)
        case .lost(let uri), .link(let uri):
            let path = uri.prefix { $0 != "?" && $0 != "#" }
            return path.split(separator: "/").last.map(String.init) ?? uri
        }
    }

    /// What a pull reads at `path`; nil when it can read nothing there.
    static func readable(at path: [UInt8], _ fileSystem: POSIXTreeFileSystem) -> Readable? {
        guard let name = utf8(lastComponent(of: path)), let resolved = resolved(path), let text = utf8(resolved),
            let status = try? fileSystem.status(of: resolved, in: treeRootDirectory),
            status.kind == .regular || status.kind == .directory, LocalItem.openForReading(text) == 0
        else { return nil }
        let type =
            status.kind == .regular
            ? utf8(lastComponent(of: resolved)).flatMap(X11TypeVocabulary.type(ofFileNamed:)) : nil
        return Readable(name: name, path: text, status: status, type: type ?? TypeDescriptor())
    }

    /// The file or folder at `path`, as a pull reads it; nil when it is lost.
    private static func file(at path: [UInt8], _ fileSystem: POSIXTreeFileSystem) -> File? {
        guard let found = readable(at: path, fileSystem),
            let kind = ClipboardHeldFile.Kind.onVolume(
                found.status,
                estimatingFolder: {
                    LocalItem.estimatedByteCount(ofFolderAt: Array(found.path.utf8), fileSystem: fileSystem)
                })
        else { return nil }
        let url = URL(fileURLWithPath: found.path, isDirectory: found.status.kind == .directory)
        return File(name: found.name, url: url, kind: kind, type: found.type)
    }

    /// `path` with every symlink in it resolved, `realpath(3)`; nil when it names nothing.
    private static func resolved(_ path: [UInt8]) -> [UInt8]? {
        (path + [0]).withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { name -> [UInt8]? in
                guard let start = name.baseAddress, let result = realpath(start, nil) else { return nil }
                defer { free(result) }
                return Array(UnsafeRawBufferPointer(start: result, count: strlen(result)))
            }
        }
    }

    /// The last component of `path`, its trailing slashes dropped.
    private static func lastComponent(of path: [UInt8]) -> [UInt8] {
        let slash = UInt8(ascii: "/")
        var trimmed = path[...]
        while trimmed.count > 1, trimmed.last == slash { trimmed.removeLast() }
        return Array(trimmed.split(separator: slash).last ?? trimmed)
    }

    /// `bytes` as text when they are UTF-8.
    private static func utf8(_ bytes: [UInt8]) -> String? {
        let text = String(decoding: bytes, as: UTF8.self)
        return Array(text.utf8) == bytes ? text : nil
    }
}
#endif
