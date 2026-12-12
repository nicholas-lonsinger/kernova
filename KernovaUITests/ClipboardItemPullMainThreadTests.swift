import AppKit
import Foundation
import KernovaAgentCore
import KernovaClipboardItems
import KernovaSynchronization
import KernovaTestSupport
import KernovaWire
import Testing

@testable import KernovaKit
@testable import KernovaPasteboard

/// A peer's item pulled by a paste fired on the main thread: the publisher's
/// hold runs the application's event loop instead of parking. It needs a live
/// `NSApplication`, which only this app-hosted bundle has.
@Suite("Item pulls on the main thread", .caseScoped)
@MainActor
struct ClipboardItemPullMainThreadTests {
    /// Completes each pull from a block performed on the main run loop, which
    /// only a turning loop runs.
    private final class RunLoopPuller: ClipboardItemPulling {
        let stagingRoot = TestStagingRoot().root

        func pullBytes(item: Int, representation: Int, completion: @escaping @Sendable (Data?) -> Void) {
            RunLoop.main.perform { completion(Data("live".utf8)) }
        }

        func pullFile(item: Int, representation: Int, completion: @escaping @Sendable (URL?) -> Void) {
            RunLoop.main.perform { completion(nil) }
        }

        func pullOwned(
            item: Int, representation: Int, arrival: ItemArrival?, ended: @escaping @Sendable (URL?) -> Void
        ) -> any ClipboardOwnedPull {
            RunLoop.main.perform { ended(nil) }
            return EndedPull()
        }
    }

    /// A hold on an owned pull the puller ends with nothing.
    private struct EndedPull: ClipboardOwnedPull {
        func cancel() {}
        func release() {}
    }

    @Test("a main-thread paste keeps the run loop turning: a block performed on it completes the pull")
    func performedMainRunLoopBlockCompletesPull() throws {
        let waits = Locked<[NestedEventLoopWait]>([])
        var text = Representation()
        text.type = TypeDescriptor(appleUTI: NSPasteboard.PasteboardType.string.rawValue)
        text.storage = .inline
        var item = OfferedItem()
        item.representations = [text]
        guard
            case .publish(let publication, _) = ClipboardPromisePolicy.plan(
                [item], offer: Data(repeating: 1, count: 16), concealed: false, puller: RunLoopPuller(), room: .max,
                vocabulary: PasteboardTypeVocabulary())
        else {
            Issue.record("the text is not published")
            return
        }
        let specs = ClipboardPasteboardPublisher.itemSpecs(
            for: publication,
            eventLoopWait: {
                let wait = NestedEventLoopWait.current()
                if let wait { waits.withLock { $0.append(wait) } }
                return wait
            })

        // A parked main thread could never run the completion.
        let served = try #require(specs.first).provide(NSPasteboard.PasteboardType.string.rawValue)

        #expect(served == Data("live".utf8))
        let waitsTaken = waits.withLock { $0 }
        try #require(waitsTaken.count == 1)
        #expect(waitsTaken[0].endingsForTesting == [.resolved])
    }
}
