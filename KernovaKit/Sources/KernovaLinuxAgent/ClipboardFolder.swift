#if os(Linux)
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaAgentCore
import KernovaClipboardItems
import KernovaFileTree
import KernovaFUSE
import KernovaLogging
import KernovaWire
import KernovaX11Clipboard

/// The folder a GNOME guest pastes the far side's files from: a read-only FUSE filesystem mounted for the session's
/// user, each published offer a directory named by its token, each item a directory named by its index holding the
/// item under its own name, as the offer states it. A file is pulled as it is first read and read as it lands; a folder
/// lands whole as it is first listed. Each lands in a landing of the folder's own, which goes with its offer.
final class ClipboardFolder: ClipboardFileFolder {
    private let mount: FUSEMount

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "ClipboardFolder")

    private init(mount: FUSEMount) {
        self.mount = mount
    }

    /// Mounts the folder in a directory of this process's own under `parent`; `ended` hears once that the mount
    /// went other than by ``close(then:)``.
    static func mount(under parent: URL, ended: @escaping @Sendable () -> Void) throws(FUSEMountFailure)
        -> ClipboardFolder
    {
        ClipboardFolder(mount: try FUSEMount.mount(under: parent, ended: ended))
    }

    func publish(_ publication: ClipboardPublication) -> (any ClipboardFolderRegistration)? {
        var published: [FUSEPublishedItem] = []
        var representations: [Int: (representation: Int, size: UInt64?)] = [:]
        for item in publication.items {
            guard
                let representation = item.flavors.lazy.compactMap({ flavor -> Int? in
                    if case .file(let representation) = flavor { representation } else { nil }
                }).first
            else { continue }
            let offered = item.offered.representations[representation]
            guard offered.hasFacts else {
                Self.logger.log(.error, "Left out item \(item.index, privacy: .public) of an offer: it states no entry")
                continue
            }
            let facts = offered.facts
            let isFolder = offered.storage == .folder
            published.append(
                FUSEPublishedItem(
                    index: item.index, name: [UInt8](offered.name), kind: isFolder ? .folder : .file(size: facts.size),
                    mode: facts.mode, modificationTime: FileTime(facts.modificationTime)))
            representations[item.index] = (representation, isFolder ? nil : facts.size)
        }
        guard !published.isEmpty else { return nil }
        let puller = publication.puller
        let pulled = representations
        let registration = mount.publish(offer: Self.directoryName(publication.offer), items: published) {
            index, version, events in
            guard let (representation, size) = pulled[index] else {
                events.ended(nil)
                return Hold(pull: nil)
            }
            let arrival = size.map { size in
                ItemArrival(
                    size: size, version: version.map(Kernova_V2_Timespec.init),
                    began: { file, time in events.arrived(Arriving(file: file), FileTime(time)) },
                    advanced: events.advanced)
            }
            let pull = puller.pullOwned(item: index, representation: representation, arrival: arrival) { url in
                events.ended(
                    url.flatMap { url in
                        url.withUnsafeFileSystemRepresentation { path in
                            path.map { Array(UnsafeRawBufferPointer(start: $0, count: strlen($0))) }
                        }
                    })
            }
            return Hold(pull: pull)
        }
        return registration.map { Registration(mount: self.mount, registration: $0) }
    }

    /// Unmounts the folder, failing what of it is still read, then calls `completion`.
    func close(then completion: @escaping @Sendable () -> Void) {
        mount.close(then: completion)
    }

    /// An offer's directory: its token in lowercase hexadecimal.
    private static func directoryName(_ token: Data) -> [UInt8] {
        let digits = Array("0123456789abcdef".utf8)
        return token.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 0x0F)]] }
    }

    private struct Registration: ClipboardFolderRegistration {
        let mount: FUSEMount
        let registration: FUSERegistration

        var paths: [[UInt8]] { registration.paths }

        func withdraw() {
            mount.withdraw(registration)
        }
    }

    /// The filesystem's hold on an owned pull; nil for one that never began.
    private struct Hold: FUSEPull {
        let pull: (any ClipboardOwnedPull)?

        func cancel() { pull?.cancel() }
        func release() { pull?.release() }
    }

    /// A file the sink lands, read as the filesystem reads a file arriving.
    private struct Arriving: FUSEArrivingFile {
        let file: any ItemArrivingFile

        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) -> Int? {
            file.read(into: buffer, at: offset)
        }

        func close() { file.close() }
    }
}

extension FileTime {
    /// The time `timespec` states.
    fileprivate init(_ timespec: Kernova_V2_Timespec) {
        self.init(seconds: timespec.seconds, nanoseconds: Int64(timespec.nanoseconds))
    }
}

extension Kernova_V2_Timespec {
    /// The time `time` is.
    fileprivate init(_ time: FileTime) {
        self.init()
        seconds = time.seconds
        nanoseconds = UInt32(clamping: time.nanoseconds)
    }
}
#endif
