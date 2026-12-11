import AppKit
import Foundation
import KernovaClipboardItems
import KernovaKit
import KernovaSynchronization

/// The grants of access to files and folders this process took reading one pasteboard generation's
/// `public.file-url`s, held while anything holds this and let go once nothing does.
///
/// Only the first read of an item's `public.file-url` in a generation takes a grant, and once that grant is given
/// back no later read of the generation takes it again (docs/research/2026-11-18-pasteboard-file-grants.md). So
/// every read of a generation shares this one access while it lives, and whatever reaches a file by its path holds
/// the access as long as it does; a clipboard's serves keep it while the pasteboard stands at the generation
/// (``keepWhileStanding()``). A grant is given back by path, so one whose path's folder is gone stays with the process
/// when let go.
@MainActor
public final class PasteboardFileAccess {
    /// What this process read of one pasteboard generation.
    private final class Generation {
        weak var pasteboard: (any ClipboardReadPasteboard)?
        let changeCount: Int
        /// The items whose `public.file-url` this process has read in the generation, granted or not.
        var read: Set<Int> = []
        /// The access holding the generation's grants, while anything holds it.
        weak var access: PasteboardFileAccess?
        /// The access kept while the pasteboard stands at the generation, and the watch that lets it go
        /// (``PasteboardFileAccess/keepWhileStanding()``).
        var kept: (access: PasteboardFileAccess, watch: ClipboardPasteboardWatch.Observation)?

        init(pasteboard: any ClipboardReadPasteboard, changeCount: Int) {
            self.pasteboard = pasteboard
            self.changeCount = changeCount
        }
    }

    /// Each pasteboard's generation this process read last, by the pasteboard's identity.
    private static var generations: [ObjectIdentifier: Generation] = [:]

    private let generation: Generation
    private let grants: SandboxFileGrants
    /// The grant the generation's first read of each item took, by item.
    private var granted: [Int: SandboxFileGrants.Grant] = [:]

    private init(generation: Generation, grants: SandboxFileGrants) {
        self.generation = generation
        self.grants = grants
    }

    /// The access a read of `pasteboard` as it stands at `changeCount` takes its grants into: the one every read of
    /// that generation shares while anything holds it.
    static func reading(_ pasteboard: any ClipboardReadPasteboard, at changeCount: Int) -> PasteboardFileAccess {
        let key = ObjectIdentifier(pasteboard)
        let generation: Generation
        if let last = generations[key], last.pasteboard === pasteboard, last.changeCount == changeCount {
            if let access = last.access { return access }
            generation = last
        } else {
            generations = generations.filter { $0.value.pasteboard != nil }
            generation = Generation(pasteboard: pasteboard, changeCount: changeCount)
            generations[key] = generation
        }
        let access = PasteboardFileAccess(generation: generation, grants: pasteboard.fileGrants)
        generation.access = access
        return access
    }

    /// Keeps this access, while it holds a grant, until a poll of the pasteboard finds it moved on from the
    /// generation this access reads — in the watch's ``ClipboardPasteboardWatch/Turn/standingWrites`` turn, before
    /// any read that poll starts: a later serve of the generation reaches a file only through what was kept. One keep
    /// per generation, whichever serves ask; nothing once the pasteboard has moved on.
    func keepWhileStanding() {
        guard let pasteboard = generation.pasteboard, pasteboard.changeCount == generation.changeCount,
            generation.kept == nil, holdsGrants
        else { return }
        let generation = generation
        let watch = ClipboardPasteboardWatch.observe(pasteboard, in: .standingWrites) { [weak generation] in
            guard let generation, generation.pasteboard?.changeCount != generation.changeCount else { return }
            generation.kept?.watch.cancel()
            generation.kept = nil
        }
        generation.kept = (self, watch)
    }

    /// The `public.file-url` of `item`, the generation's item `index`, read now. The generation's first read of
    /// it took a grant of what it names, which this access holds.
    func fileURL(ofItem index: Int, _ item: any ClipboardPasteboardItemReading) -> String? {
        let string = item.string(forType: .fileURL)
        guard let string, let url = URL(string: string), url.isFileURL, generation.read.insert(index).inserted
        else { return string }
        granted[index] = grants.pasteboardGranted(url)
        return string
    }

    /// The file URL each of `pasteboard`'s items names as it stands now, read into the access every read of it
    /// shares, and that access, which whatever reads the files holds until it has.
    public static func readFileURLs(
        from pasteboard: any ClipboardReadPasteboard
    ) -> (urls: [URL], access: PasteboardFileAccess) {
        let access = reading(pasteboard, at: pasteboard.changeCount)
        let urls = pasteboard.items.enumerated().compactMap { index, item in
            access.fileURL(ofItem: index, item).flatMap(URL.init(string:)).flatMap { $0.isFileURL ? $0 : nil }
        }
        return (urls, access)
    }

    /// A hold on this access, and so on every grant it holds, until the hold is released, from any thread: what a
    /// serve's file or folder is read under.
    func retained() -> any ClipboardAccessHold {
        Retention(self)
    }

    /// Whether this holds any grant.
    var holdsGrants: Bool { !granted.isEmpty }

    /// Holds an access until released.
    private final class Retention: ClipboardAccessHold {
        private let access: Locked<PasteboardFileAccess?>

        init(_ access: PasteboardFileAccess) {
            self.access = Locked(access)
        }

        func release() {
            access.withLock { $0 = nil }
        }
    }
}
