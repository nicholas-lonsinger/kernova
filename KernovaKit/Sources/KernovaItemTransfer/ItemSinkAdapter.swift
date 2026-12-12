// The adapters land and serve through POSIX directories, which only Darwin and Linux have here.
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
import KernovaAgentRuntime
import KernovaContainer
import KernovaContainerPipeline
import KernovaFileTree
import KernovaSynchronization
import KernovaTreeTransfer
import KernovaWire

/// Lands the far side's items as `ItemSinkEffect` asks: a staged representation, INLINE as much as FILE or
/// FOLDER, through a `TreeReceiver` staging beside its landing's directory and publishing under the landing's
/// name, or creating it at its landing's exact path, its landed bytes charged to the order's budget when it has
/// one; an INLINE one landing in memory decoded there, charged to that budget likewise, and published as its
/// bytes. Each pull's work runs on a queue of its own, and each report of bytes consumed carries how far the
/// pull has landed.
public final class ItemSinkAdapter<FileSystem: MutableTreeFileSystem>: ItemSink {
    private enum Pull {
        /// Landing through `receiver`, its own file handed to `arrival` as it lands when there is one.
        case receiving(TreeReceiver<FileSystem>, arrival: ItemArrival?)
        case inline(InlineReceiver)
        /// The sink refused the pull; later bytes are dropped.
        case refused

        /// How far a pull still receiving has landed.
        var landing: ItemLandingProgress {
            switch self {
            case .receiving(let receiver, _):
                ItemLandingProgress(landed: receiver.landedByteCount, declared: receiver.declaredByteCount)
            case .inline(let receiver):
                ItemLandingProgress(landed: UInt64(receiver.bytes.count), declared: receiver.declaredBytes)
            case .refused:
                .none
            }
        }
    }

    private let fileSystem: FileSystem
    private let decodingWorkers: Int
    private let pulls = PullLanes<Pull>(label: "app.kernova.item-sink")

    /// A sink landing through `fileSystem`, decompressing LZ4 chunks on `decodingWorkers` lanes per pull.
    ///
    /// - Parameters:
    ///   - fileSystem: The calls a landing makes.
    ///   - decodingWorkers: The lanes each pull decompresses on; by default `TransferCompression`'s count for
    ///     this machine's active cores.
    public init(
        fileSystem: FileSystem,
        decodingWorkers: Int = TransferCompression.decodingWorkers(
            receivingCores: ProcessInfo.processInfo.activeProcessorCount)
    ) {
        self.fileSystem = fileSystem
        self.decodingWorkers = decodingWorkers
    }

    /// The pull of representation `representation` of item `item` of the far side's offer `token`, to land as
    /// `landing` says, its landed bytes charged to `budget` beside `byteCeiling`: it decodes every codec this
    /// sink does, and lands compressed the decmpfs types the volume holding the landing reads back
    /// (`DecmpfsMatrix.acceptedTypes`); a memory landing takes none.
    ///
    /// The volume is asked through the landing's directory, or, for an exact path, through an empty file created
    /// at that path and removed again: the path is the one thing on the volume an exact-path landing may open.
    ///
    /// - Throws: `WireError` `WRITE_FAILED` when the landing's directory cannot be opened, its exact path
    ///   cannot be created, or its volume asked.
    public func order(
        token: Data, item: UInt32, representation: UInt32, byteCeiling: UInt64, landing: ItemLanding,
        budget: ByteBudget? = nil
    ) throws(WireError) -> ItemPullOrder {
        var request = PullRequest()
        request.token = token
        request.item = item
        request.representation = representation
        request.byteCeiling = byteCeiling
        request.codecs = [.lz4]
        switch landing {
        case .memory:
            break
        case .staged(let directory, _):
            do {
                let opened = try fileSystem.openLandingDirectory(Array(directory.utf8))
                defer { fileSystem.close(opened) }
                request.decmpfsTypes = try DecmpfsMatrix.acceptedTypes(landingIn: opened, on: fileSystem).sorted()
            } catch {
                throw WireError(.writeFailed, posixErrno: error.code, debugDetail: "the landing's directory: \(error)")
            }
        case .exactPath(let path):
            request.decmpfsTypes = try Self.acceptedTypes(at: Array(path.utf8), on: fileSystem).sorted()
        }
        return ItemPullOrder(request, landing: landing, budget: budget)
    }

    /// The decmpfs types a pull landing at exactly `path` accepts, asked through an empty file created there
    /// exclusively and removed again.
    private static func acceptedTypes(at path: [UInt8], on fileSystem: FileSystem) throws(WireError) -> Set<UInt32> {
        guard path.first == UInt8(ascii: "/") else {
            throw WireError(.writeFailed, posixErrno: EINVAL, debugDetail: "the landing's path is not absolute")
        }
        let probe: Int32
        do {
            probe = try fileSystem.createFile(path, in: treeRootDirectory)
        } catch {
            throw WireError(.writeFailed, posixErrno: error.code, debugDetail: "the landing's path: \(error)")
        }
        let types = Result { () throws(TreeFileSystemError) in
            try DecmpfsMatrix.acceptedTypes(landingIn: probe, on: fileSystem)
        }
        fileSystem.close(probe)
        let removed = Result { () throws(TreeFileSystemError) in
            try fileSystem.remove(path, in: treeRootDirectory, isDirectory: false)
        }
        do {
            try removed.get()
            return try types.get()
        } catch {
            throw WireError(.writeFailed, posixErrno: error.code, debugDetail: "the landing's volume: \(error)")
        }
    }

    /// Carries out `effect` on its pull's queue, reporting through `reporter`.
    public func handle(_ effect: ItemSinkEffect, reporter: ItemSinkReporter) {
        switch effect {
        case .begin(let id, let order, let representation):
            let acceptance = Self.acceptance(of: order, storage: representation.storage)
            pulls.open(PullKey(connection: reporter.connection, id: id)) { [fileSystem, decodingWorkers] in
                switch Self.begin(acceptance, order, fileSystem: fileSystem, decodingWorkers: decodingWorkers) {
                case .success(let pull):
                    return pull
                case .failure(let error):
                    reporter.report(.refused(id, error))
                    return .refused
                }
            }
        case .bytes(let id, let bytes):
            pulls.run(PullKey(connection: reporter.connection, id: id)) { [fileSystem] pull in
                do throws(WireError) {
                    switch pull {
                    case .receiving(let receiver, let arrival):
                        try Self.wire { () throws(TreeWriteFailure) in try receiver.receive(bytes) }
                        Self.handOver(receiver, to: arrival, fileSystem: fileSystem)
                    case .inline(var receiver):
                        // Its bytes then have one owner, so appending to them never copies them.
                        pull = .refused
                        try receiver.receive(bytes)
                        pull = .inline(receiver)
                    case .refused: return
                    }
                    reporter.report(.consumed(id, bytes.count, pull.landing))
                } catch {
                    pull = .refused
                    reporter.report(.refused(id, error))
                }
            }
        case .finish(let id):
            pulls.run(PullKey(connection: reporter.connection, id: id)) { [fileSystem] pull in
                do throws(WireError) {
                    switch pull {
                    case .receiving(let receiver, let arrival):
                        try Self.wire { () throws(TreeWriteFailure) in try receiver.finish() }
                        Self.handOver(receiver, to: arrival, fileSystem: fileSystem)
                    case .inline(var receiver):
                        // Its bytes then have one owner, so appending to them never copies them.
                        pull = .refused
                        try receiver.finish()
                        pull = .inline(receiver)
                    case .refused: return
                    }
                    // Entries still decompressing at the stream's end land in the finish.
                    reporter.report(.consumed(id, 0, pull.landing))
                    reporter.report(.verified(id))
                } catch {
                    pull = .refused
                    reporter.report(.refused(id, error))
                }
            }
        case .commit(let id):
            pulls.close(PullKey(connection: reporter.connection, id: id)) { pull in
                switch pull {
                case .receiving(let receiver, _):
                    do throws(WireError) {
                        let landed = try Self.wire { () throws(TreeWriteFailure) in try receiver.publish() }
                        reporter.report(.published(id, .named(Data(landed))))
                    } catch {
                        reporter.report(.publishFailed(id, error))
                    }
                case .inline(let receiver):
                    receiver.keep()
                    reporter.report(.published(id, .inline(receiver.bytes)))
                case .refused, nil:
                    reporter.report(
                        .publishFailed(id, WireError(.internal, debugDetail: "a commit of a pull the sink refused")))
                }
            }
        case .abort(let id):
            // Dropping a receiver removes everything it created, and gives back what it charged.
            pulls.close(PullKey(connection: reporter.connection, id: id), dropped: { reporter.report(.aborted(id)) })
        }
    }

    /// Drops every pull's landing now, removing what each created, and returns once all are removed — one
    /// already aborted included: for a process about to exit, which would never run the aborts its core emits.
    /// Each pull's work already queued runs first; the core's later effects land nothing, a pull's begin included,
    /// and a later commit or abort is answered as one of a pull that holds nothing.
    public func discardForTermination() {
        pulls.closeAll()
    }

    /// A pull's receiver, or why it cannot begin.
    private static func begin(
        _ acceptance: ContainerAcceptance, _ order: ItemPullOrder, fileSystem: FileSystem, decodingWorkers: Int
    ) -> Result<Pull, WireError> {
        switch order.landing {
        case .memory:
            return .success(.inline(InlineReceiver(accepting: acceptance, budget: order.budget)))
        case .exactPath(let path):
            return .success(
                .receiving(
                    TreeReceiver(
                        exactPath: Array(path.utf8), accepting: acceptance, decodingWorkers: decodingWorkers,
                        fileSystem: fileSystem, budget: order.budget),
                    arrival: nil))
        case .staged(let directory, let name):
            let path = Array(directory.utf8)
            do {
                let destination = try fileSystem.openLandingDirectory(path)
                return .success(
                    .receiving(
                        TreeReceiver(
                            name: PublishName(name), accepting: acceptance, decodingWorkers: decodingWorkers,
                            fileSystem: fileSystem, destination: destination, destinationPathByteCount: path.count,
                            budget: order.budget, opensRoot: order.arrival != nil),
                        arrival: order.arrival))
            } catch {
                return .failure(
                    WireError(.writeFailed, posixErrno: error.code, debugDetail: "the landing's directory: \(error)"))
            }
        }
    }

    /// What `order` accepts for a representation of `storage`: its root file held to its arrival's size and
    /// version when it has one.
    private static func acceptance(of order: ItemPullOrder, storage: Representation.Storage) -> ContainerAcceptance {
        var acceptance = ContainerAcceptance(order.request, storage: storage)
        acceptance.expectedRoot = order.arrival.map { ContainerRootExpectation(size: $0.size, version: $0.version) }
        return acceptance
    }

    /// Hands `arrival` the root file `receiver` opened to read, once, with the time its entry declares, then how far
    /// it reads as landed: after the writes it counts, so every byte below the count reads as it landed.
    private static func handOver(_ receiver: TreeReceiver<FileSystem>, to arrival: ItemArrival?, fileSystem: FileSystem)
    {
        guard let arrival else { return }
        if let reader = receiver.takeRootReader() {
            arrival.fileBegan(
                LandingFileReader(reader, on: fileSystem),
                modificationTime: receiver.rootModificationTime ?? Kernova_V2_Timespec())
        }
        if let readable = receiver.rootReadable { arrival.fileAdvanced(readable: readable) }
    }

    /// Runs `body`, throwing its failure as the error a pull ends with.
    private static func wire<Result>(_ body: () throws(TreeWriteFailure) -> Result) throws(WireError) -> Result {
        do {
            return try body()
        } catch {
            throw WireError(received: error.wireError)
        }
    }
}

extension PublishName {
    /// The receiver's form of a landing's name.
    init(_ name: ItemLandingName) {
        switch name {
        case .exactly(let name): self = .exactly(Array(name))
        case .keepingBoth(let name): self = .keepingBoth(Array(name))
        }
    }
}

/// A root file the sink opened to read as it lands, read through the file system that landed it, and closed once its
/// owner closes it or lets it go.
final class LandingFileReader<FileSystem: TreeFileSystem & Sendable>: ItemArrivingFile {
    private let fileSystem: FileSystem
    private let descriptor: Locked<Int32?>

    init(_ descriptor: Int32, on fileSystem: FileSystem) {
        self.fileSystem = fileSystem
        self.descriptor = Locked(descriptor)
    }

    deinit {
        close()
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) -> Int? {
        descriptor.withLock { descriptor in
            guard let descriptor, offset <= UInt64(Int64.max) else { return nil }
            return try? fileSystem.read(descriptor, into: buffer, at: Int64(offset))
        }
    }

    func close() {
        guard let open = descriptor.withLock({ $0.take() }) else { return }
        fileSystem.close(open)
    }
}

/// An INLINE representation's container decoded into the bytes of its one DATA entry, held to its acceptance's
/// byte ceiling by the decoder, and to its budget, when it has one, by charging each byte as it decodes; what it
/// charged returns to the budget unless ``keep()`` runs.
struct InlineReceiver {
    private var decoder: ContainerDecoder
    private let acceptance: ContainerAcceptance
    private let account: ByteBudget.Account?
    /// The DATA entry's bytes so far.
    private(set) var bytes = Data()

    /// The bytes the DATA entry declares, once its header decoded.
    var declaredBytes: UInt64 { decoder.declaredBytes }

    init(accepting acceptance: ContainerAcceptance, budget: ByteBudget? = nil) {
        decoder = ContainerDecoder(accepting: acceptance)
        self.acceptance = acceptance
        account = budget?.account()
    }

    /// Makes what it charged the budget's for good: its bytes are published.
    func keep() {
        account?.keep()
    }

    /// Takes the container's next bytes.
    mutating func receive(_ data: Data) throws(WireError) {
        decoder.feed(data)
        try drain()
    }

    /// Confirms the container ended whole.
    mutating func finish() throws(WireError) {
        try drain()
        do {
            try decoder.finish()
        } catch {
            throw error.wireError(acceptance)
        }
    }

    private mutating func drain() throws(WireError) {
        while let event = try nextEvent() {
            switch event {
            case .bytes(let data):
                try charge(UInt64(data.count))
                bytes.append(data)
            case .zeros(let count):
                try charge(count)
                bytes.append(Data(count: Int(count)))
            default: break
            }
        }
    }

    private mutating func nextEvent() throws(WireError) -> TreeEvent? {
        do {
            return try decoder.next()
        } catch {
            throw error.wireError(acceptance)
        }
    }
}

extension InlineReceiver {
    /// Charges `count` decoded bytes to the budget, or refuses them `TOO_LARGE` when it has fewer left.
    fileprivate func charge(_ count: UInt64) throws(WireError) {
        guard let account, !account.charge(count) else { return }
        throw WireError(
            .tooLarge, limit: account.budget.limit, debugDetail: "over the budget of every landing it shares")
    }
}

extension ContainerError {
    /// The error a pull ends with for this refusal under `acceptance`.
    func wireError(_ acceptance: ContainerAcceptance) -> WireError {
        WireError(
            errorCode, limit: errorCode == .tooLarge ? acceptance.byteCeiling : 0, debugDetail: "\(self)")
    }
}
#endif
