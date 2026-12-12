import AppKit
import Foundation
import KernovaAgentCore
import KernovaClipboardItems
import KernovaLogging
import KernovaSynchronization
import KernovaTestSupport
import KernovaTransferProgress
import KernovaWire
import Testing

@testable import KernovaPasteboard

/// The readout of the guest's pulls of the Mac's copy: a Cancel the run is still under way for withdraws the Mac's
/// offer `CANCELLED` once, and no later pull of it begins a readout; one after the run's readout ended reaches
/// nothing, and the offer still serves. A concealed copy's run, either way across, holds no byte figure.
@Suite("Serve Cancel", .caseScoped)
@MainActor
struct ClipboardServeCancelTests {
    /// What the host's end withdrew.
    private struct Withdrawal: Equatable, Sendable {
        let token: Data
        let code: ErrorCode
    }

    /// A connection that opens every offer at once and opens no pull, recording what the end offers, withdraws and
    /// pulls; it reads the far side's `items`.
    private final class RecordingHostLink: ClipboardHostItemLink, Sendable {
        private struct State {
            var offers: [ItemOffer] = []
            var withdrawn: [Withdrawal] = []
            var pulls = 0
        }

        let items: [OfferedItem]
        let changed = AsyncGate()
        private let state = Locked(State())

        init(items: [OfferedItem] = []) {
            self.items = items
        }

        var offers: [ItemOffer] { state.withLock(\.offers) }
        var withdrawn: [Withdrawal] { state.withLock(\.withdrawn) }
        var pullCount: Int { state.withLock(\.pulls) }

        func offerItems(_ offer: ItemOffer, _ completion: @escaping @Sendable (WireError?) -> Void) {
            state.withLock { $0.offers.append(offer) }
            completion(nil)
            changed.notify()
        }

        func requestOffer(_ token: Data, _ completion: @escaping @Sendable (WireError?) -> Void) {
            completion(WireError(.cancelled, debugDetail: "this side asks for nothing here"))
        }

        func withdrawOffer(_ token: Data, code: ErrorCode) {
            state.withLock { $0.withdrawn.append(Withdrawal(token: token, code: code)) }
            changed.notify()
        }

        func releaseOffer(_ token: Data) {}
        func refuseOffer(_ token: Data, _ error: WireError) {}

        func readItem(_ token: Data, item: UInt32, _ completion: @escaping @Sendable (OfferedItem?) -> Void) {
            completion(items.indices.contains(Int(item)) ? items[Int(item)] : nil)
        }

        func pullItem(
            _ order: ItemPullOrder, _ completion: @escaping @Sendable (Result<ItemPullID, WireError>) -> Void
        ) {
            state.withLock { $0.pulls += 1 }
            changed.notify()
        }

        func cancelPull(_ id: ItemPullID) {}

        func order(
            token: Data, item: UInt32, representation: UInt32, byteCeiling: UInt64, landing: ItemLanding,
            account: ByteBudget.Account?
        ) throws(WireError) -> ItemPullOrder {
            var request = PullRequest()
            request.token = token
            request.item = item
            request.representation = representation
            request.byteCeiling = byteCeiling
            return ItemPullOrder(request, landing: landing, account: account)
        }
    }

    /// Where the Cancel lands in a run of the guest's pulls of three items.
    enum CancelPoint: CaseIterable, Sendable {
        /// The first item's content was served, and its serve has not ended.
        case withAServeInFlight
        /// The first item landed, and the guest has not asked for the second yet.
        case betweenTwoItems
        /// The run's readout ended at its idle gap, the reporter not yet told: a Cancel clicked on the readout it
        /// still shows.
        case afterTheIdleTerminal
    }

    private static let logger = KernovaLogger(subsystem: "app.kernova.tests", category: "ClipboardServeCancelTests")

    private let staging = TestStagingRoot()

    /// The host's end over a fake pasteboard only the test polls, reporting on `reporter` with no reveal delay and
    /// timed on `clock`, offering at every copy over `link`.
    private func hostEnd(
        _ pasteboard: FakePasteboard, reporter: ClipboardTransferReporter, clock: GatedEngineClock,
        link: RecordingHostLink
    ) async throws -> ClipboardEnd<ClipboardHost> {
        let clipboard = NSPasteboardClipboard(
            pasteboard: pasteboard, providerRegistry: LazyClipboardProviderRegistry(), ledger: ClipboardWriteLedger())
        let end = ClipboardEnd<ClipboardHost>(
            clipboard: clipboard, gate: .everyCopy, stagingLabel: "serve-cancel", stagingRoot: staging.root,
            pasteCeiling: { ClipboardPasteLimit.defaultBytes },
            reports: ClipboardEndReports(reporter: reporter, peerName: { "guest" }, revealDelay: 0, clock: clock),
            logger: Self.logger)
        end.setMayOffer(true)
        end.linkChanged(link)
        try await drainMainQueue()
        return end
    }

    /// Copies `items` on the Mac and waits for the end to offer them on `link`, open: the offer's token.
    private func copy(
        _ items: [[(type: NSPasteboard.PasteboardType, data: Data)]], on pasteboard: FakePasteboard,
        link: RecordingHostLink
    ) async throws -> Data {
        pasteboard.setItems(items)
        ClipboardPasteboardWatch.pollForTesting(pasteboard)
        try await link.changed.wait { link.offers.count == 1 }
        try await drainMainQueue()
        return try #require(link.offers.first).token
    }

    private nonisolated static func pull(_ stream: UInt32) -> ItemPullID {
        ItemPullID(generation: ConnectionGeneration(rawValue: 1), stream: StreamID(rawValue: stream))
    }

    private static func request(_ token: Data, item: UInt32) -> PullRequest {
        var request = PullRequest()
        request.token = token
        request.item = item
        return request
    }

    /// Holds the main thread until `done` reads true, so main-queue work queued meanwhile waits behind it; false
    /// at the backstop.
    private static func hold(until done: Locked<Bool>) -> Bool {
        let backstop = Date(timeIntervalSinceNow: testWaitBackstop)
        while !done.withLock({ $0 }) {
            guard Date() < backstop else { return false }
            Thread.sleep(forTimeInterval: 0.001)
        }
        return true
    }

    @Test(
        "A Cancel mid-run withdraws the Mac's offer once; one after the run's readout ended leaves it served",
        arguments: CancelPoint.allCases)
    func cancel(at point: CancelPoint) async throws {
        let pasteboard = FakePasteboard(pollsOnlyWhenTold: true)
        let reporter = ClipboardTransferReporter(clock: GatedEngineClock())
        let clock = GatedEngineClock()
        let link = RecordingHostLink()
        let end = try await hostEnd(pasteboard, reporter: reporter, clock: clock, link: link)
        let token = try await copy(
            ["one", "two", "three"].map { [(type: .string, data: Data($0.utf8))] }, on: pasteboard, link: link)

        let first = Self.request(token, item: 0)
        let served = try await BlockingCall { end.content(Self.pull(1), first) }.returned()
        #expect((try? served.get()) != nil)
        try await drainMainQueue()
        let readout = try #require(reporter.report.running.first, "the guest's pull shows no readout")
        #expect(readout.gesture == .peerAsk)
        #expect(readout.direction == .outbound)

        switch point {
        case .withAServeInFlight:
            let progress = ItemServeProgress(read: 2, declared: 3)
            end.deliver(.serveAdvanced(.clipboard, Self.pull(1), first, progress), on: link)
            #expect(reporter.cancel(readout.operationID))
            // The withdrawal resets the pull it cut short.
            end.deliver(
                .serveEnded(.clipboard, Self.pull(1), first, .closed(.resetLocally(WireError(.itemOfferStale)))),
                on: link)
        case .betweenTwoItems:
            end.deliver(.serveEnded(.clipboard, Self.pull(1), first, .landed), on: link)
            #expect(reporter.cancel(readout.operationID))
        case .afterTheIdleTerminal:
            end.deliver(.serveEnded(.clipboard, Self.pull(1), first, .landed), on: link)
            let gap = try #require(clock.parked.first { $0.seconds == ClipboardTransferOperation.defaultIdleGap })
            let terminalRan = Locked(false)
            Task.detached {
                await clock.completion(of: gap)
                terminalRan.withLock { $0 = true }
            }
            clock.release(gap)
            try #require(Self.hold(until: terminalRan))
            #expect(!reporter.cancel(readout.operationID))
        }
        try await drainMainQueue()

        // The guest asks for the next item before the withdrawal reaches its end.
        let second = Self.request(token, item: 1)
        let next = BlockingCall { end.content(Self.pull(3), second) }
        switch point {
        case .withAServeInFlight, .betweenTwoItems:
            #expect(link.withdrawn == [Withdrawal(token: token, code: .cancelled)])
            #expect((try? await next.returned().get()) == nil)
            try await drainMainQueue()
            #expect(reporter.report.running.isEmpty)
            end.deliver(
                .offerEnded(.clipboard, .local, token: token, .resetLocally(WireError(.cancelled))), on: link)
            try await drainMainQueue()
            #expect(reporter.report.refusal == nil)
            #expect(link.withdrawn.count == 1)
        case .afterTheIdleTerminal:
            #expect(link.withdrawn.isEmpty)
            #expect((try? await next.returned().get()) != nil)
            try await drainMainQueue()
            #expect(reporter.report.running.map(\.operationID).contains { $0 != readout.operationID })
        }
    }

    // Rated S2 + D2: an app in the guest that reads a little of a file the Mac changed since its copy, closes it and
    // opens it again gets "Input/output error" with no notice on the Mac to copy it again, whenever the reopen joins
    // the run before the first read's cancel ends there.
    @Test("A run reports what a serve of it failed with, though the far side cancelled another of it")
    func cancelledServeLeavesFailureReported() async throws {
        let pasteboard = FakePasteboard(pollsOnlyWhenTold: true)
        let reporter = ClipboardTransferReporter(clock: GatedEngineClock())
        let clock = GatedEngineClock()
        let link = RecordingHostLink()
        let end = try await hostEnd(pasteboard, reporter: reporter, clock: clock, link: link)
        let token = try await copy([[(type: .string, data: Data("one".utf8))]], on: pasteboard, link: link)
        let request = Self.request(token, item: 0)
        for pull in [Self.pull(1), Self.pull(3)] {
            _ = try await BlockingCall { end.content(pull, request) }.returned()
        }
        try await drainMainQueue()

        end.deliver(
            .serveEnded(.clipboard, Self.pull(1), request, .closed(.resetByPeer(WireError(.cancelled)))), on: link)
        end.deliver(
            .serveEnded(.clipboard, Self.pull(3), request, .closed(.resetByPeer(WireError(.itemChanged)))), on: link)
        // The run ends at its idle gap, failed.
        let gap = try #require(
            clock.parked.first { $0.seconds == ClipboardTransferOperation.defaultIdleGap }, "the run ended at once")
        clock.release(gap)
        await clock.completion(of: gap)
        try await drainMainQueue()
        #expect(reporter.report.refusal?.failure == .itemFailed(.changed(entry: nil)))
    }

    /// Which way a concealed copy crosses.
    enum Direction: CaseIterable, Sendable {
        /// The guest pulls the Mac's copy.
        case served
        /// The Mac pastes the guest's.
        case pulled
    }

    @Test("A concealed copy's run holds no byte figure, either way across", arguments: Direction.allCases)
    func concealedRunCountsItems(_ direction: Direction) async throws {
        let pasteboard = FakePasteboard(pollsOnlyWhenTold: true)
        let reporter = ClipboardTransferReporter(clock: GatedEngineClock())
        let password = Data("hunter2".utf8)
        var text = Representation()
        text.type = TypeDescriptor(appleUTI: NSPasteboard.PasteboardType.string.rawValue)
        text.storage = .inline
        text.sizeEstimate = UInt64(password.count)
        var item = OfferedItem()
        item.representations = [text]
        let link = RecordingHostLink(items: [item])
        let end = try await hostEnd(pasteboard, reporter: reporter, clock: GatedEngineClock(), link: link)

        var paste: BlockingCall<Data?>?
        switch direction {
        case .served:
            let concealed = NSPasteboard.PasteboardType(ClipboardSnapshotPolicy.concealedMarkerUTI)
            let token = try await copy(
                [[(type: .string, data: password), (type: concealed, data: Data())]], on: pasteboard, link: link)
            try #require(link.offers.first?.concealed == true)
            let request = Self.request(token, item: 0)
            _ = try await BlockingCall { end.content(Self.pull(1), request) }.returned()
            end.deliver(
                .serveAdvanced(
                    .clipboard, Self.pull(1), request,
                    ItemServeProgress(read: UInt64(password.count), declared: UInt64(password.count))),
                on: link)
        case .pulled:
            let token = Data(repeating: 7, count: 16)
            end.deliver(
                .offerReceived(
                    ItemSetHeaderValue(feature: .clipboard, token: token, concealed: true, count: 1, request: Data())),
                on: link)
            try await pasteboard.changed.wait { !pasteboard.promisedTypes.isEmpty }
            paste = BlockingCall { pasteboard.invokeProvider(forType: .string, itemIndex: 0) }
            try await link.changed.wait { link.pullCount == 1 }
        }
        try await drainMainQueue()
        let readout = try #require(reporter.report.running.first, "the run shows no readout")
        #expect(!readout.bytesKnown)
        if let paste {
            // The pull never opens: the Cancel answers the paste.
            #expect(reporter.cancel(readout.operationID))
            #expect(try await paste.returned() == nil)
        }
    }
}
