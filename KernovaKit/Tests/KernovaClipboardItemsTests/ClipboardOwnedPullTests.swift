#if canImport(Darwin) || os(Linux)
import Foundation
import KernovaAgentCore
import KernovaLogging
import KernovaPortableTestSupport
import KernovaStaging
import KernovaSynchronization
import KernovaWire
import Testing

@testable import KernovaClipboardItems

/// An owned pull's landing, through every order its caller can let go of it in and every way the pull can end: what
/// it landed is gone from staging once its caller has let go of it and it has ended, and its caller hears its end only
/// while it holds it.
@Suite("An owned pull's landing")
struct ClipboardOwnedPullTests {
    /// When the caller lets go of the pull.
    enum LetGo: CaseIterable, Sendable {
        case cancelledInFlight, releasedInFlight, afterItEnded
    }

    /// How the pull ends.
    enum Ending: CaseIterable, Sendable {
        case landed, failed
    }

    @Test(
        "A landing goes once its caller lets go and the pull has ended, in either order",
        arguments: LetGo.allCases, Ending.allCases)
    func landingGoes(_ letGo: LetGo, _ ending: Ending) throws {
        let scratch = try PortableScratchDirectory(prefix: "ClipboardOwnedPullTests")
        let link = RecordingLink()
        let offer = Self.offer(link: link, staging: scratch.url)
        let heard = Locked<[URL?]>([])
        let hold = offer.pullOwned(item: 0, representation: 0, arrival: nil) { url in heard.withLock { $0.append(url) }
        }
        let (id, directory) = try #require(link.opened.withLock { $0.first })

        if letGo != .afterItEnded {
            letGo == .cancelledInFlight ? hold.cancel() : hold.release()
            #expect(link.cancelled.withLock { $0 } == (letGo == .cancelledInFlight ? [id] : []))
        }
        // The sink lands the file under its name, or fails and removes it, and the pull ends.
        switch ending {
        case .landed:
            try Data("bytes".utf8).write(to: directory.appendingPathComponent("a"))
            offer.ended(id, .landed(.named(Data("a".utf8))))
        case .failed:
            offer.ended(id, .failed(WireError(.readFailed)))
        }
        if letGo == .afterItEnded {
            #expect(heard.withLock { $0 } == [ending == .landed ? directory.appendingPathComponent("a") : nil])
            hold.release()
        } else {
            #expect(heard.withLock { $0 }.isEmpty, "the caller heard the end of a pull it let go of")
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path), "\(directory.path) is still in staging")
    }

    // MARK: - Support

    /// An offer of one item, a FILE named `a`, pulled over `link` into staging under `staging`.
    private static func offer(link: RecordingLink, staging: URL) -> ClipboardRemoteOffer {
        var representation = Representation()
        representation.storage = .file
        representation.name = Data("a".utf8)
        var item = OfferedItem()
        item.representations = [representation]
        let root = ProcessStagingRoot(parent: staging.appendingPathComponent("staging", isDirectory: true))
        return ClipboardRemoteOffer(
            header: ItemSetHeaderValue(
                feature: .clipboard, token: Data(repeating: 7, count: 16), concealed: false, count: 1),
            items: [item], link: link, staging: ClipboardFileStaging(label: "test", root: root), generation: 0,
            ceiling: { 1 << 30 }, registry: ClipboardPullRegistry(),
            logger: KernovaLogger(subsystem: "app.kernova", category: "test"), readouts: nil, landed: {},
            cancelled: { _ in })
    }
}

/// A link that opens every pull at once, recording each with the directory it lands in, and each cancel.
private final class RecordingLink: ClipboardItemLink {
    let opened = Locked<[(ItemPullID, URL)]>([])
    let cancelled = Locked<[ItemPullID]>([])

    func offerItems(_ offer: ItemOffer, _ completion: @escaping @Sendable (WireError?) -> Void) {}
    func withdrawOffer(_ token: Data, code: ErrorCode) {}
    func releaseOffer(_ token: Data) {}
    func refuseOffer(_ token: Data, _ error: WireError) {}
    func readItem(_ token: Data, item: UInt32, _ completion: @escaping @Sendable (OfferedItem?) -> Void) {}

    func pullItem(_ order: ItemPullOrder, _ completion: @escaping @Sendable (Result<ItemPullID, WireError>) -> Void) {
        guard case .staged(let directory, _) = order.landing else { return completion(.failure(WireError(.internal))) }
        let id = ItemPullID(
            generation: ConnectionGeneration(rawValue: 1),
            stream: StreamID(rawValue: UInt32(opened.withLock { $0.count }) * 2 + 2))
        opened.withLock { $0.append((id, URL(fileURLWithPath: directory, isDirectory: true))) }
        completion(.success(id))
    }

    func cancelPull(_ id: ItemPullID) {
        cancelled.withLock { $0.append(id) }
    }

    func order(
        token: Data, item: UInt32, representation: UInt32, byteCeiling: UInt64, landing: ItemLanding,
        budget: ByteBudget?
    ) throws(WireError) -> ItemPullOrder {
        var request = PullRequest()
        request.token = token
        request.item = item
        request.representation = representation
        request.byteCeiling = byteCeiling
        return ItemPullOrder(request, landing: landing, budget: budget)
    }
}
#endif
