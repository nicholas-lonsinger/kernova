#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

import KernovaAgentCore
import KernovaAgentHost
import KernovaAgentRuntime
import KernovaAgentSimulation
import KernovaFileTree
import KernovaItemTransfer
import KernovaPortableTestSupport
import KernovaWire
import Testing

/// A session peer's DROP against a real hub: the host offers files from a source folder, and the peer lands
/// them in its Downloads folder.
@Suite("Drop receiver")
struct DropReceiverTests {
    /// A hub serving DROP from `source`, and a session peer whose drops land in the scratch Downloads folder.
    private final class Bench: Sendable {
        let scratch: PortableScratchDirectory
        let harness: HubHarness
        let runtime: PeerAgentRuntime
        let hostEvents = Recorder<ItemTransferEvent>()
        let landed = Recorder<[String]>()

        var source: String { scratch.path + "/source" }

        /// A bench whose peer lands through `landing` in `Downloads`, or, `linked`, in the `Linked Downloads`
        /// folder that `Downloads` is a symlink to.
        init(landingThrough landing: InterposedFileSystem = InterposedFileSystem(), linked: Bool = false) async throws {
            scratch = try PortableScratchDirectory(prefix: "drop-receiver")
            let root = scratch.path
            let downloads = root + "/Downloads"
            try FileManager.default.createDirectory(atPath: root + "/source", withIntermediateDirectories: true)
            if linked {
                try FileManager.default.createDirectory(
                    atPath: root + "/Linked Downloads", withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(atPath: downloads, withDestinationPath: "Linked Downloads")
            } else {
                try FileManager.default.createDirectory(atPath: downloads, withIntermediateDirectories: true)
            }
            let (source, hostEvents, landed) = (root + "/source", hostEvents, landed)
            let hostRouter = ItemFeatureRouter<PeerHandle>(
                drop: ItemFeatureOwner(
                    usable: { _ in }, events: { _, event in hostEvents.record(event) },
                    content: { _, _, representation in
                        .success(.tree(path: source + "/" + String(decoding: representation.name, as: UTF8.self)))
                    }), logger: Fixture.logger)
            harness = HubHarness(
                policy: SimItems.policy(PolicySnapshot()),
                items: ItemAdapters(
                    source: ItemSourceAdapter(fileSystem: POSIXTreeFileSystem(), logger: Fixture.logger) {
                        hostRouter.content($0, $1, $2, $3)
                    },
                    sink: MemoryItems(), features: hostRouter.features),
                itemEvents: { hostRouter.deliver($0) })
            try await harness.attached()
            let items = SessionPeerItems(
                fileSystem: landing, subsystem: "app.kernova.test", dropFolder: { downloads },
                dropLanded: { landed.record($0.paths) })
            runtime = PeerAgentRuntime(
                claim: Fixture.peerClaim, state: Fixture.peerState, logs: nil, update: nil, items: items,
                dialer: HubDialer(harness: harness), scheduler: SystemScheduler(), logger: Fixture.logger,
                handlers: PeerAgentRuntime.Handlers(stop: { _ in }))
            runtime.start()
            _ = try await harness.snapshot { $0.consolePeers[.drop] != nil }
        }

        func write(_ contents: String, to relative: String) throws {
            try Data(contents.utf8).write(to: URL(fileURLWithPath: source + "/" + relative))
        }

        /// Offers the source entries `names` as one drop, each a FILE or, ending in `/`, a FOLDER.
        func drop(_ names: [String], token tag: UInt8 = 1) async throws -> Result<PeerHandle, WireError> {
            let items = names.map { name -> [Representation] in
                var representation = Representation()
                representation.storage = name.hasSuffix("/") ? .folder : .file
                representation.name = Data((name.hasSuffix("/") ? String(name.dropLast()) : name).utf8)
                return [representation]
            }
            return try await Backstop("harness.hub.offerItems").park { resume in
                harness.hub.offerItems(SimItems.offer(tag, items), feature: .drop) {
                    resume($0)
                }
            }
        }

        /// How the host's drop offer `tag` ended, once it has.
        func offerEnd(_ tag: UInt8 = 1, fileID: String = #fileID, line: Int = #line) async throws -> StreamClosure {
            var waiter = hostEvents.waiter()
            let ended = try await waiter.next(fileID: fileID, line: line) {
                if case .offerEnded(.drop, .local, SimItems.token(tag), _) = $0 { true } else { false }
            }
            guard case .offerEnded(_, _, _, let closure) = ended else { preconditionFailure() }
            return closure
        }

        func close() async throws {
            try await Backstop("runtime.close").park { resume in runtime.close { resume(()) } }
            harness.hub.close()
        }
    }

    @Test(
        "An item the host cannot serve is skipped and the rest lands; the host hears that serve end, naming it, first")
    func unservableItemIsSkipped() async throws {
        let bench = try await Bench()
        try bench.write("b", to: "b.txt")

        _ = try await bench.drop(["gone.txt", "b.txt"]).get()

        var landed = bench.landed.waiter()
        #expect(try await landed.next { _ in true } == [bench.scratch.path + "/Downloads/b.txt"])
        #expect(try await bench.offerEnd() == .completed(remoteEndBody: Data()))
        let events = bench.hostEvents.elements
        let unserved = events.firstIndex {
            guard case .serveEnded(.drop, _, let request, .closed(.resetLocally(let error))) = $0 else { return false }
            return request.item == 0 && error.code == .readFailed && error.item?.path == [Data("gone.txt".utf8)]
        }
        let released = events.firstIndex {
            if case .offerEnded(.drop, .local, _, .completed) = $0 { true } else { false }
        }
        #expect(try #require(unserved) < (try #require(released)))
        try await bench.close()
    }

    @Test("A Downloads folder that is a symlink takes the drop where it leads")
    func linkedFolderTakesTheDrop() async throws {
        let bench = try await Bench(linked: true)
        try bench.write("a", to: "a.txt")

        _ = try await bench.drop(["a.txt"]).get()

        guard try await bench.offerEnd() == .completed(remoteEndBody: Data()) else {
            Issue.record("the drop was refused")
            return try await bench.close()
        }
        var landed = bench.landed.waiter()
        #expect(try await landed.next { _ in true } == [bench.scratch.path + "/Downloads/a.txt"])
        #expect(FileManager.default.contents(atPath: bench.scratch.path + "/Linked Downloads/a.txt") == Data("a".utf8))
        try await bench.close()
    }

    @Test("A dropped item that can't be written stops the drop: the host hears it refused, never released")
    func unwritableItemStopsTheDrop() async throws {
        let bench = try await Bench(landingThrough: InterposedFileSystem(writeFailure: EIO))
        try bench.write("a", to: "a.txt")
        // Empty, it lands with no write, so a drop that went on past the first item would land it and release.
        try bench.write("", to: "b.txt")

        _ = try await bench.drop(["a.txt", "b.txt"]).get()

        guard case .resetByPeer(let refusal) = try await bench.offerEnd() else {
            Issue.record("the drop was not refused")
            return try await bench.close()
        }
        #expect(refusal.code == .writeFailed)
        try await bench.close()
    }
}
#endif
