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
import KernovaWire
import KernovaX11Clipboard

/// The folder a GNOME guest pastes the far side's files from: a read-only FUSE filesystem mounted for the session's
/// user, each published offer a directory named by its token, each item a directory named by its index holding the
/// item under its own name, landed whole by its publication's pull at its first lookup.
final class ClipboardFolder: ClipboardFileFolder {
    private let mount: FUSEMount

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
        var representations: [Int: Int] = [:]
        for item in publication.items {
            guard
                let representation = item.flavors.lazy.compactMap({ flavor -> Int? in
                    if case .file(let representation) = flavor { representation } else { nil }
                }).first
            else { continue }
            let offered = item.offered.representations[representation]
            published.append(
                FUSEPublishedItem(index: item.index, name: [UInt8](offered.name), isFolder: offered.storage == .folder))
            representations[item.index] = representation
        }
        guard !published.isEmpty else { return nil }
        let puller = publication.puller
        let pulled = representations
        let registration = self.mount.publish(offer: Self.directoryName(publication.offer), items: published) {
            index, landed in
            guard let representation = pulled[index] else { return landed(nil) }
            puller.pullFile(item: index, representation: representation) { url in
                landed(
                    url.flatMap { url in
                        url.withUnsafeFileSystemRepresentation { path in
                            path.map { Array(UnsafeRawBufferPointer(start: $0, count: strlen($0))) }
                        }
                    })
            }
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
}
#endif
