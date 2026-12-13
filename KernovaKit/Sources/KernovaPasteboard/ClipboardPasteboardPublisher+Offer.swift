import AppKit
import Foundation
import KernovaClipboardItems
import KernovaKit
import KernovaLogging
import KernovaSynchronization

extension ClipboardPasteboardPublisher {
    nonisolated private static let logger = KernovaLogger(
        subsystem: "app.kernova", category: "ClipboardPasteboardPublisher")

    /// The longest a paste's provider holds its thread for a pull: 120 s, when
    /// `NSPasteboard.dataForType(_:)` abandons a promise, and past Finder's
    /// 60 s (docs/research/2026-07-27-pasteboard-promise-deadlines.md). By
    /// then the reader has given up, so the provider answering nothing is all
    /// that is left to do.
    nonisolated static let pasteRequesterDeadline: TimeInterval = 120

    /// Writes `publication`: one pasteboard item per published item, each flavor promised under its type and pulled
    /// through the publication's puller only when a consumer asks for it — a paste, or another app reading the
    /// pasteboard — the consumer's thread held while the pull runs (``ThreadHold/Wait``) for no longer than
    /// ``pasteRequesterDeadline``, after which the consumer gets nothing and the pull runs on. False when the
    /// pasteboard refused it.
    ///
    /// A concealed offer marks each item with `org.nspasteboard.ConcealedType`. The write serves the offer the
    /// publication names, so ``retractWrite(servingOffer:withdrawing:)`` withdraws it once that offer ends;
    /// `onReleased` runs once the pasteboard holds nothing of the write (``write(_:source:onReleased:)``).
    func publish(_ publication: ClipboardPublication, onReleased: @escaping @MainActor @Sendable () -> Void) -> Bool {
        guard write(Self.itemSpecs(for: publication), source: publication, onReleased: onReleased) else {
            Self.logger.log(.error, "The pasteboard refused an offer's write")
            return false
        }
        return true
    }

    /// The item specs promising `publication`, as ``publish(_:onReleased:)`` writes them, each fire taking its
    /// main-thread wait from `eventLoopWait`. An item promising a file URL is marked with the staging root the
    /// publication's puller lands its file under (``ClipboardStagingRetirement/marker(landingUnder:)``).
    ///
    /// A file flavor is promised as the `public.file-url` of the file its pull landed, the only mechanism by which a
    /// Finder **Paste** creates a file. Verified 2026-08-15 (macOS 26): an `NSFilePromiseProvider` written to
    /// `NSPasteboard.general` advertises its promise types, but ⌘V in Finder creates nothing and TextEdit pastes
    /// nothing, and neither calls the provider's delegate; a `public.file-url` on the same pasteboard pastes in both.
    nonisolated static func itemSpecs(
        for publication: ClipboardPublication,
        eventLoopWait: @escaping @Sendable () -> NestedEventLoopWait? = { NestedEventLoopWait.current() }
    ) -> [ItemSpec] {
        let puller = publication.puller
        // The markers are written as data, so they stay with whatever of the item a retraction keeps.
        let concealment: [(type: String, bytes: Data)] =
            publication.concealed ? [(ClipboardSnapshotPolicy.concealedMarkerUTI, Data())] : []
        let staging = ClipboardStagingRetirement.marker(landingUnder: puller.stagingRoot)
        return publication.items.map { item in
            let types = item.flavors.map { flavor in
                switch flavor {
                case .inline(let name, _): name
                case .file: ItemSpec.fileURLType
                }
            }
            let flavors = Dictionary(uniqueKeysWithValues: zip(types, item.flavors))
            let markers = concealment + (types.contains(ItemSpec.fileURLType) ? [staging] : [])
            return ItemSpec(data: markers, types: types) { type in
                switch flavors[type] {
                case .inline(_, let representation)?:
                    return held(eventLoopWait) {
                        puller.pullBytes(item: item.index, representation: representation, completion: $0)
                    }
                case .file(let representation)?:
                    return held(eventLoopWait) {
                        // Never let go of: the pasteboard keeps the URL as data for as long as the write stands.
                        _ = puller.pullFile(item: item.index, representation: representation, arrival: nil, ended: $0)
                    }
                    .map { Data($0.absoluteString.utf8) }
                case nil:
                    return nil
                }
            }
        }
    }

    /// Holds the provider's thread while the pull `start` begins runs to its
    /// completion, as ``ThreadHold/Wait`` holds it, for no longer than ``pasteRequesterDeadline``.
    ///
    /// - Returns: what the pull completed with; nil once the deadline passed first,
    ///   the pull running on, or without starting it on the main thread where
    ///   no event-loop wait is available.
    nonisolated private static func held<Value: Sendable>(
        _ eventLoopWait: () -> NestedEventLoopWait?,
        start: (_ completion: @escaping @Sendable (Value?) -> Void) -> Void
    ) -> Value? {
        guard let wait = ThreadHold.Wait(eventLoop: eventLoopWait()) else {
            logger.log(.notice, "A paste fired on the main thread outside its run loop's base; nothing pulled")
            return nil
        }
        let completed = Locked<Value??>(nil)
        start { value in
            let isFirst = completed.withLock { completed -> Bool in
                guard case .none = completed else { return false }
                completed = .some(value)
                return true
            }
            if isFirst { wait.wake() }
        }
        let deadline = DispatchTime.now() + pasteRequesterDeadline
        guard let value = wait.hold(deadline: deadline, until: { completed.withLock { $0 } }) else {
            logger.log(
                .notice,
                "A paste gave up on its pull after \(pasteRequesterDeadline, privacy: .public) s; the pull runs on")
            return nil
        }
        return value
    }
}
