#if canImport(Darwin) || os(Linux)
import Foundation
import KernovaAgentCore
import KernovaClipboardItems
import KernovaStaging
import KernovaWire
import Testing

@testable import KernovaX11Clipboard

/// What the selection offers for a Mac copy of an image file, which the Mac's offer carries as the file and, inline,
/// its picture. The expected targets are what a GNOME Files copy of files offers an X11 client (#2264 §2, observed on
/// Ubuntu 26.04.1 and Fedora 45; `nautilus_clipboard_prepare_for_files` and GTK 4.22.4's file-list serializers): the
/// file list and its paths as text, beside Files' own type and the portal types, which Kernova does not offer. Files'
/// paste takes a picture over a file list (`paste_files`, `src/nautilus-files-view.c` 46.2:2882, 50.2:2771).
@Suite("X11 publication")
struct X11PublicationTests {
    /// Never asked: publishing pulls nothing.
    private struct Unpulled: ClipboardItemPulling {
        let stagingRoot = ProcessStagingRoot(parent: URL(fileURLWithPath: "/nonexistent"))
        func pullBytes(item: Int, representation: Int, completion: @escaping @Sendable (Data?) -> Void) {}
        func pullFile(item: Int, representation: Int, completion: @escaping @Sendable (URL?) -> Void) {}

        func pullOwned(
            item: Int, representation: Int, arrival: ItemArrival?, ended: @escaping @Sendable (URL?) -> Void
        ) -> any ClipboardOwnedPull {
            ended(nil)
            return EndedPull()
        }
    }

    /// A Finder copy of `pic.png`: the file, then its bytes inline as `image/png`.
    private static let imageFile: OfferedItem = {
        var file = Representation()
        file.type.mime = "image/png"
        file.storage = .file
        file.sizeEstimate = 644_947
        var picture = Representation()
        picture.type.mime = "image/png"
        picture.storage = .inline
        var item = OfferedItem()
        item.representations = [file, picture]
        return item
    }()

    /// The names of the targets the selection offers for the image file, its files served from a folder (`absence`
    /// nil) or absent, and landing at most `room` bytes.
    private static func targets(absence: ClipboardFilesAbsence?, room: Int) -> Set<String> {
        let plan = ClipboardPromisePolicy.plan(
            [imageFile], offer: Data(repeating: 1, count: 16), concealed: false, puller: Unpulled(), room: room,
            vocabulary: X11TypeVocabulary(filesAbsence: absence))
        let publication: ClipboardPublication
        switch plan {
        case .publish(let published, _), .filesNotPublished(let published?, _, _):
            publication = published
        default:
            Issue.record("nothing published: \(plan)")
            return []
        }
        // The folder gives each published file a path, as `ClipboardFolderRegistration.paths` does.
        let paths = publication.items.flatMap { item in
            item.flavors.compactMap { flavor -> [UInt8]? in
                guard case .file = flavor else { return nil }
                return Array("/run/user/1000/kernova-agent/clipboard/1/mount/01/\(item.index)/pic.png".utf8)
            }
        }
        let offered = X11SelectionClipboard.offered(publication, paths: paths, atoms: Simulation.atoms)
        return Set(offered.map { Atoms.names[Int($0.target.rawValue) - 300] })
    }

    @Test("A Mac copy of an image file offers what a Files copy does while its file is published, else its picture")
    func imageFileOffersWhatFilesCopyOffers() {
        #expect(
            Self.targets(absence: nil, room: .max) == ["text/uri-list", "text/plain;charset=utf-8", "UTF8_STRING"])
        #expect(Self.targets(absence: .fuseMissing, room: .max) == ["image/png"])
        #expect(Self.targets(absence: nil, room: 1) == ["image/png"])
    }
}
/// A hold on an owned pull a fake puller ended at once.
private struct EndedPull: ClipboardOwnedPull {
    func cancel() {}
    func release() {}
}
#endif
