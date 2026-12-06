import Foundation
import KernovaAgentCore
import KernovaAgentHost
import KernovaCommandModel
import KernovaKit
import KernovaTestSupport
import KernovaTransferProgress
import KernovaWire
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// What a drop onto a VM's display asks of its agent hub, seen through a probe standing in for the hub's
/// connections: the DROP offer, what serving its pulls reads, and what each way the offer ends reports.
@MainActor
@Suite("Hub drop service", .caseScoped)
struct HubDropServiceTests {
    private let scratch = TestScratchDirectory(prefix: "HubDropServiceTests")

    init() throws {
        try FileManager.default.createDirectory(at: scratch.url, withIntermediateDirectories: true)
    }

    /// A running macOS instance whose hub's transport is `probe`, with one connection accepted through it,
    /// whose peer is DROP's console peer unless `console` is false.
    private func instance(_ probe: AgentHubProbe, console: Bool = true) async throws -> VMInstance {
        let instance = VMInstanceFixture.make(
            name: "Drop VM", guestOS: .macOS, lifecycle: .running(sessionID: UUID()), agentConnector: probe
        ) { $0.lastSeenAgentVersion = "1.0 (1)" }
        instance.beginSessionContextForTesting()
        instance.attachAgentTransport(probe)
        try await probe.changed.wait { probe.isStarted }
        #expect(probe.connect())
        guard console else { return instance }
        probe.deliver(.role(.helloReceived(Self.claim, Self.onConsole)), fromConnection: 0)
        probe.deliver(.role(.featuresChanged(Self.features)), fromConnection: 0)
        try await waitForChange { instance.displayDropAvailability == .available }
        return instance
    }

    private static let claim = PeerClaim(
        role: .sessionPeer, scope: .user, os: .macOS, architecture: .arm64, versionLabel: "1.0 (1)",
        instanceID: Data(repeating: 1, count: 16))
    private static let onConsole = PeerSessionState(console: .on, sessionID: "2", userName: "pbear")
    /// DROP usable on the connection, as the host's endpoint merges it: the host owns no other item feature.
    private static let features = FeatureStatusTable([
        (FeatureID.itemTransfer, Availability<Data>.available(Data())), (.drop, .available(Data())),
    ])

    /// A pasteboard holding one file URL per item of `urls`.
    private func pasteboard(_ urls: [URL]) -> FakePasteboard {
        let pasteboard = FakePasteboard()
        pasteboard.setFiles(urls)
        return pasteboard
    }

    /// The first DROP offer the hub sent its connection, once it has.
    private func sentOffer(_ probe: AgentHubProbe) async throws -> (ItemRequestID, ItemOffer) {
        try await probe.changed.wait { !probe.dropOffers.isEmpty }
        return try #require(probe.dropOffers.first)
    }

    private func file(_ name: String, _ contents: String) throws -> URL {
        let url = scratch.url.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }
}

extension HubDropServiceTests {
    @Test(
        "A drop holds each dropped file's grant until its offer ends, however it ends, then gives it back",
        arguments: [
            StreamClosure.completed(remoteEndBody: Data()),
            .resetByPeer(WireError(.writeFailed)), .resetLocally(WireError(.cancelled)), .connectionLost,
        ])
    func dropHoldsGrantsUntilItEnds(ending: StreamClosure) async throws {
        let probe = AgentHubProbe()
        let instance = try await instance(probe)
        let dropped = try file("a.txt", "a")
        let board = pasteboard([dropped])
        #expect(instance.dropOnGuest(board, promises: []))
        let (request, offer) = try await sentOffer(probe)
        probe.deliver(.itemReply(request, .offered(nil)), fromConnection: 0)
        #expect(board.sandbox.grants(of: dropped) == 1)

        probe.deliver(.items(.offerEnded(.drop, .local, token: offer.token, ending)), fromConnection: 0)

        try await board.sandbox.changed.wait { board.sandbox.grants(of: dropped) == 0 }
        #expect(board.sandbox.unheldGiveBacks.isEmpty)
        #expect(instance.dropService.openOffersForTesting == 0)
    }

    @Test("A drop the hub does not offer gives its files' grants back")
    func refusedDropGivesGrantsBack() async throws {
        let probe = AgentHubProbe()
        let instance = try await instance(probe, console: false)
        let dropped = try file("a.txt", "a")
        let board = pasteboard([dropped])

        #expect(instance.dropService.drop(board, promises: [], peerName: "Drop VM"))

        try await waitForChange { instance.clipboardTransferReport.failure != nil }
        try await board.sandbox.changed.wait { board.sandbox.grants(of: dropped) == 0 }
        #expect(board.sandbox.unheldGiveBacks.isEmpty)
    }

    @Test("A released drop reports what landed of what was dropped, naming the file its read left out")
    func releaseNamesTheFileLeftOut() async throws {
        let probe = AgentHubProbe()
        let instance = try await instance(probe)
        let unreadable = try file("secret.txt", "s")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadable.path) }

        #expect(instance.dropOnGuest(pasteboard([try file("a.txt", "a"), unreadable]), promises: []))
        let (request, offer) = try await sentOffer(probe)
        #expect(offer.items.count == 1)
        probe.deliver(.itemReply(request, .offered(nil)), fromConnection: 0)
        probe.deliver(
            .items(.offerEnded(.drop, .local, token: offer.token, .completed(remoteEndBody: Data()))),
            fromConnection: 0)

        try await waitForChange { instance.clipboardTransferReport.failure != nil }
        var account = ItemAccount(items: 2)
        account.landed = 1
        account.unreadable = .one(entry: ItemEntry(["secret.txt"]))
        #expect(instance.clipboardTransferReport.failure == .shortfall(account))
    }

    @Test(
        "A released drop counts an item whose serve this Mac ended unread as not landed, naming the entry it failed at"
    )
    func releaseNamesTheEntryNotServed() async throws {
        let probe = AgentHubProbe()
        let instance = try await instance(probe)
        let folder = scratch.url.appendingPathComponent("photos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        #expect(instance.dropOnGuest(pasteboard([try file("a.txt", "a"), folder]), promises: []))
        let (request, offer) = try await sentOffer(probe)
        #expect(offer.items.count == 2)
        probe.deliver(.itemReply(request, .offered(nil)), fromConnection: 0)
        var pull = PullRequest()
        pull.token = offer.token
        pull.item = 1
        let unread = WireError(
            .readFailed, item: ItemFailureValue(path: [Data("photos".utf8), Data("locked.bin".utf8)]))
        probe.deliver(
            .items(.serveEnded(.drop, Self.pullID, pull, .closed(.resetLocally(unread)))), fromConnection: 0)
        probe.deliver(
            .items(.offerEnded(.drop, .local, token: offer.token, .completed(remoteEndBody: Data()))),
            fromConnection: 0)

        try await waitForChange { instance.clipboardTransferReport.failure != nil }
        var account = ItemAccount(items: 2)
        account.landed = 1
        account.unreadable = .one(entry: ItemEntry(["photos", "locked.bin"]))
        #expect(instance.clipboardTransferReport.failure == .shortfall(account))
    }

    @Test(
        "A Cancel on a drop whose offer the guest has not yet answered withdraws it CANCELLED once the hub opens it, and reports no failure"
    )
    func cancelBeforeTheOfferOpensWithdrawsIt() async throws {
        let probe = AgentHubProbe()
        let instance = try await instance(probe)
        let dropped = try file("a.txt", "a")
        let board = pasteboard([dropped])
        #expect(instance.dropOnGuest(board, promises: []))
        let (request, offer) = try await sentOffer(probe)

        // The readout stands at none sent while the guest has pulled nothing.
        try await waitForChange { instance.clipboardTransferReport.running != nil }
        let readout = try #require(instance.clipboardTransferReport.running)
        #expect(!readout.hasBegun && readout.isCancellable)
        #expect(instance.clipboardTransfers.cancel(readout.operationID))

        probe.deliver(.itemReply(request, .offered(nil)), fromConnection: 0)

        let withdrawal = HostCommand.items(.withdraw(token: offer.token, code: .cancelled))
        try await probe.changed.wait { probe.commands.contains(withdrawal) }
        try await board.sandbox.changed.wait { board.sandbox.grants(of: dropped) == 0 }
        #expect(instance.clipboardRefusal == nil)
        #expect(instance.dropService.openOffersForTesting == 0)
    }

    /// A pull of the probe's connection.
    private static let pullID = ItemPullID(generation: ConnectionGeneration(rawValue: 1), stream: StreamID(rawValue: 2))
}

extension AgentHubProbe {
    /// Each DROP offer the hub sent, with the request it awaits the answer of.
    fileprivate var dropOffers: [(ItemRequestID, ItemOffer)] {
        commands.compactMap { command in
            guard case .items(.offer(let id, let offer, .drop)) = command else { return nil }
            return (id, offer)
        }
    }
}

extension ClipboardTransferReport {
    /// The refusal this report stands for, if it is one.
    fileprivate var failure: ClipboardTransferFailure? {
        guard case .finished(let finish) = self else { return nil }
        return finish.failure
    }

    /// The readout this report shows running, if it shows one.
    fileprivate var running: ClipboardProgressSnapshot? {
        guard case .running(let snapshot, _) = self else { return nil }
        return snapshot
    }
}
