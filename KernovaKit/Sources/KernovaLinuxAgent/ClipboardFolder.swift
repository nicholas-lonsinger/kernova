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

import KernovaClipboardItems
import KernovaFUSE
import KernovaSynchronization
import KernovaWire
import KernovaX11Clipboard

/// The folder a GNOME guest pastes the far side's files from: a read-only FUSE filesystem mounted for the session's
/// user, each published offer a directory named by its token, each item a directory named by its index holding the
/// item under its own name, landed whole by its offer's pull at its first lookup.
final class ClipboardFolder: ClipboardFileFolder {
    private let mount: FUSEMount
    /// How each published item is pulled.
    private let pulls: Locked<[FUSEItem: Pull]>

    private struct Pull: Sendable {
        let puller: any ClipboardItemPulling
        let item: Int
        let representation: Int
    }

    private init(mount: FUSEMount, pulls: Locked<[FUSEItem: Pull]>) {
        self.mount = mount
        self.pulls = pulls
    }

    /// Mounts the folder in a directory of this process's own under `parent`; `ended` hears once that the mount
    /// went other than by ``close(then:)``.
    static func mount(under parent: URL, ended: @escaping @Sendable () -> Void) throws(FUSEMountFailure)
        -> ClipboardFolder
    {
        let pulls = Locked<[FUSEItem: Pull]>([:])
        let mount = try FUSEMount.mount(
            under: parent,
            landing: { item, landed in
                guard let pull = pulls.withLock({ $0[item] }) else { return landed(nil) }
                pull.puller.pullFile(item: pull.item, representation: pull.representation) { url in
                    landed(
                        url.flatMap { url in
                            url.withUnsafeFileSystemRepresentation { path in
                                path.map { Array(UnsafeRawBufferPointer(start: $0, count: strlen($0))) }
                            }
                        })
                }
            }, ended: ended)
        return ClipboardFolder(mount: mount, pulls: pulls)
    }

    func publish(_ publication: ClipboardPublication) -> [[UInt8]] {
        let offer = Self.directoryName(publication.offer)
        var published: [FUSEPublishedItem] = []
        var paths: [[UInt8]] = []
        var added: [FUSEItem: Pull] = [:]
        for item in publication.items {
            guard
                let representation = item.flavors.lazy.compactMap({ flavor -> Int? in
                    if case .file(let representation) = flavor { representation } else { nil }
                }).first
            else { continue }
            let offered = item.offered.representations[representation]
            let reference = FUSEItem(offer: offer, index: item.index)
            let name = [UInt8](offered.name)
            published.append(FUSEPublishedItem(reference, name: name, isFolder: offered.storage == .folder))
            added[reference] = Pull(puller: publication.puller, item: item.index, representation: representation)
            paths.append(
                Array(mount.mountpoint.utf8) + [0x2F] + offer + [0x2F] + Array(String(item.index).utf8) + [0x2F] + name)
        }
        guard !published.isEmpty else { return [] }
        pulls.withLock { $0.merge(added) { _, new in new } }
        mount.publish(offer: offer, items: published)
        return paths
    }

    func withdraw(offer token: Data) {
        let offer = Self.directoryName(token)
        pulls.withLock { pulls in pulls = pulls.filter { $0.key.offer != offer } }
        mount.withdraw(offer: offer)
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
}
#endif
