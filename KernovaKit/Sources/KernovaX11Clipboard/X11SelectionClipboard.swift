#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaClipboardItems
import KernovaLogging
import KernovaStaging
import KernovaSynchronization
import KernovaWire

/// What a read of a selection holder's file list alone came to.
enum X11FileListReading: Equatable, Sendable {
    /// Nothing holds the selection, or its holder lists no file list, or this client owns it.
    case noFileList
    case entries([X11FileList.Entry])
    /// The holder refused to convert the selection to the file list it lists.
    case refused
    /// The holder did not answer in time, or its answer was not read.
    case unanswered
    /// The selection moved on from the holder before it answered.
    case movedOn
}

/// Why a serve of a holder's target gave no bytes.
private enum X11ServeFailure: Error {
    /// The owner answered that it does not convert the selection to the target.
    case refused
    /// The holder does not list the target, so its owner was not asked.
    case notListed
    /// The selection moved on from the holder before its owner answered.
    case movedOn
    /// The connection ended, the clipboard closed or the serve was cancelled, whatever its owner would have answered.
    case ended
    case readFailed
    /// The owner holds more than the serve keeps, `limitBytes`.
    case tooLarge(limitBytes: UInt64)

    /// The failure as a clipboard's pull reports it.
    var clipboardError: ClipboardServeError {
        switch self {
        case .refused, .notListed, .ended: .unavailable
        case .movedOn: .movedOn
        case .readFailed: .readFailed
        case .tooLarge(let limitBytes): .tooLarge(limitBytes: limitBytes)
        }
    }
}

/// One selection of an X11 server's, through one connection: the selection as ``X11SelectionEngine`` holds it, fed the
/// server's packets in the order the server sent them and every call made here, its requests sent in the order it
/// numbered them. CLIPBOARD is a clipboard end's ``PlatformClipboard``; `XdndSelection`, which holds a drag in
/// progress, is read for its file list alone (``readFileList()``).
///
/// X11 keeps nothing beside the owner, so a retraction of either withdrawal empties the clipboard. A holding's flavor
/// its owner answers by `INCR` is spilled to a file under the staging root as it arrives, up to the pull's ceiling, and
/// served mapped.
@MainActor
public final class X11SelectionClipboard: PlatformClipboard {
    public let vocabulary: any ClipboardTypeVocabulary
    /// Never called: an X11 consumer is answered whatever it asks for.
    public var onAskRefused: (@MainActor () -> Void)?

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "X11Clipboard")

    private let setup: X11Setup
    private let channel: X11Channel
    /// Where the far side's files are served from; nil where none is, and its files are not published.
    private let files: (any ClipboardFileFolder)?
    /// Where a holding's `INCR` answers are spilled; nil on the drag selection, of which only the file list is read.
    private let stagingRoot: ProcessStagingRoot?
    private let connectionLost: @MainActor () -> Void
    private let inbox: MainActorInbox
    private var engine: X11SelectionEngine
    /// Nothing more is published, read or served: the connection ended, or ``close()`` began.
    private var ended = false
    private var closing: CheckedContinuation<Void, Never>?
    private var publications: [Int: Standing] = [:]
    private var nextPublication = 0
    /// Each read waiting, to hear what it found and the generation it found it at.
    private var reads: [Int: CheckedContinuation<(X11SelectionEngine.Reading, Int), Never>] = [:]
    private var serves: [Int: Serve] = [:]
    private var nextCall = 0
    /// Every holding source waiting to hear the clipboard move on from it.
    private var waitingSources: [X11HoldingSource] = []
    private var observers: [(observation: Weak<Observation>, changed: @MainActor () -> Void)] = []
    /// Ticks the engine while it waits on the clock.
    private var clock: Task<Void, Never>?

    /// A publication the engine holds: what hears its release, and its files' hold on the folder.
    private struct Standing {
        let publication: ClipboardPublication
        let released: @MainActor @Sendable () -> Void
        let files: (any ClipboardFolderRegistration)?

        /// It stops standing: its files' hold goes, then its owner hears it.
        @MainActor func release() {
            files?.withdraw()
            released()
        }
    }

    /// A serve waiting: what hears its end, the most bytes it keeps, and where its `INCR` chunks go.
    private struct Serve {
        let continuation: CheckedContinuation<Result<Data, X11ServeFailure>, Never>
        let byteCeiling: UInt64
        /// The chunks of a serve kept in memory, as a file list's are, which is parsed whole; nil for one spilled.
        var gathered: Data?
        /// The file the chunks of a serve not kept in memory go to, opened at its first.
        var spill: X11ReadSpill?
    }

    /// The clipboard of `connection`'s server, which it starts reading, spilling what it reads by `INCR` under
    /// `stagingRoot` and publishing the far side's files from `files`; `connectionLost` hears once that the connection
    /// ended, every publication and holding gone with it, unless it ended after ``close()`` began.
    public convenience init(
        connection: X11Connection, stagingRoot: ProcessStagingRoot, files: ClipboardFiles,
        connectionLost: @escaping @MainActor () -> Void
    ) {
        let folder: (any ClipboardFileFolder)?
        let absence: ClipboardFilesAbsence?
        switch files {
        case .folder(let published):
            (folder, absence) = (published, nil)
        case .absent(let why):
            (folder, absence) = (nil, why)
        }
        self.init(
            connection: connection, selection: .clipboard, vocabulary: X11TypeVocabulary(filesAbsence: absence),
            files: folder, stagingRoot: stagingRoot, connectionLost: connectionLost)
    }

    /// The `XdndSelection` of `connection`'s server, which it starts reading, for ``X11DragOut``: it publishes and
    /// stages nothing. `connectionLost` is as CLIPBOARD's.
    public convenience init(
        dragSelectionOf connection: X11Connection, connectionLost: @escaping @MainActor () -> Void
    ) {
        self.init(
            connection: connection, selection: .drag, vocabulary: X11TypeVocabulary(filesAbsence: nil), files: nil,
            stagingRoot: nil, connectionLost: connectionLost)
    }

    private init(
        connection: X11Connection, selection: X11Selection, vocabulary: X11TypeVocabulary,
        files: (any ClipboardFileFolder)?, stagingRoot: ProcessStagingRoot?,
        connectionLost: @escaping @MainActor () -> Void
    ) {
        self.vocabulary = vocabulary
        self.files = files
        let inbox = MainActorInbox()
        let target = Target()
        self.inbox = inbox
        self.stagingRoot = stagingRoot
        setup = connection.setup
        channel = connection.start(
            received: { packets in inbox.send { target.clipboard?.received(packets) } },
            ended: { reason in inbox.send { target.clipboard?.lost(reason) } })
        self.connectionLost = connectionLost
        engine = X11SelectionEngine(setup: connection.setup, selection: selection)
        target.clipboard = self
        apply(engine.handle(.start))
    }

    public var generation: ClipboardGeneration { ClipboardGeneration(engine.generation) }

    public var holdsOwnWrite: Bool { engine.ownGeneration == engine.generation }

    public var glance: ClipboardGlance {
        let glance = engine.glance
        return ClipboardGlance(isEmpty: glance.isEmpty, marks: ClipboardMarks(concealed: glance.concealed))
    }

    public func observe(_ changed: @escaping @MainActor () -> Void) -> any ClipboardObservation {
        let observation = Observation()
        observers.append((Weak(observation), changed))
        return observation
    }

    /// What the selection holds: each flavor its target's, a holding of plain text alone measured first and holding
    /// nothing when its text is empty; and, when its owner lists a file list that names a file
    /// (``X11FileList/Entry/isFile``), the files it names (``X11CopiedFiles``), beside every flavor but its text, which
    /// GTK writes as those files' paths, or URIs where they have none (`gdk/gdkcontentserializer.c`, GTK 4.22.4,
    /// `file_text_serializer`). A holding that moves on while its list is read is read again. Unanswered when its
    /// owner leaves the read quiet through the engine's deadline, or does not give its list.
    public func read() async -> ClipboardReading {
        while true {
            let (reading, generation) = await holderReading()
            switch reading {
            case .ownPublication:
                return .ownPublication
            case .unanswered:
                Self.logger.log(
                    .notice, "The clipboard's owner did not answer a read in time: what it holds was not read")
                return .unanswered
            case .holds(let holder, let flavors):
                guard let holder, holder.listsFiles else {
                    if holder != nil, flavors.isEmpty {
                        Self.logger.log(
                            .notice,
                            "The clipboard's owner holds nothing this side carries: no target it reads, or empty text")
                    }
                    return .holds(holding(of: holder, at: generation, flavors: flavors, files: nil))
                }
                let entries: [X11FileList.Entry]
                switch await fileList(of: holder) {
                case .entries(let listed):
                    entries = listed
                case .movedOn:
                    continue
                case .noFileList, .refused, .unanswered:
                    Self.logger.log(.notice, "The clipboard's owner did not give the files it lists")
                    return .unanswered
                }
                guard entries.contains(where: \.isFile) else {
                    return .holds(holding(of: holder, at: generation, flavors: flavors, files: nil))
                }
                let copied = await Task.detached { X11CopiedFiles(entries) }.value
                Self.logger.log(
                    .notice,
                    "The clipboard holds a copy of \(copied.files.count + copied.lost.count, privacy: .public) file(s) or folder(s): \(copied.files.count, privacy: .public) to offer, \(copied.lost.count, privacy: .public) that can't be read"
                )
                let others = flavors.filter { $0.mime != X11TypeVocabulary.plainText }
                return .holds(holding(of: holder, at: generation, flavors: others, files: copied))
            }
        }
    }

    /// The file list the selection's holder names now, reading nothing else of what it holds.
    func readFileList() async -> X11FileListReading {
        let reading = await holderReading().0
        // The connection's end and a close answer every read with nothing held.
        guard !ended else { return .unanswered }
        switch reading {
        case .ownPublication: return .noFileList
        case .unanswered: return .unanswered
        case .holds(let holder, _):
            guard let holder, holder.listsFiles else { return .noFileList }
            return await fileList(of: holder)
        }
    }

    /// Who holds the selection and what it offers, once that is resolved, with the generation it was found at.
    private func holderReading() async -> (X11SelectionEngine.Reading, Int) {
        await withCheckedContinuation { continuation in
            nextCall += 1
            reads[nextCall] = continuation
            guard !ended else { return drain() }
            apply(engine.handle(.read(id: nextCall)))
        }
    }

    /// The file list of `holder`, which lists one.
    private func fileList(of holder: X11SelectionEngine.Holder) async -> X11FileListReading {
        switch await serve(holder, target: setup.atoms.fileList, byteCeiling: .max, inMemory: true) {
        case .success(let bytes): .entries(X11FileList.entries(bytes))
        case .failure(.refused): .refused
        case .failure(.movedOn): .movedOn
        case .failure(.notListed): .noFileList
        case .failure(.ended), .failure(.readFailed), .failure(.tooLarge): .unanswered
        }
    }

    /// What `holder` holds at `generation`, as `flavors` and `files`, each fact routed to where it is served from.
    private func holding(
        of holder: X11SelectionEngine.Holder?, at generation: Int, flavors: [X11SelectionEngine.Flavor],
        files: X11CopiedFiles?
    ) -> ClipboardHolding {
        var origins: [X11HoldingSource.Origin] = []
        func route(_ origin: X11HoldingSource.Origin) -> ClipboardRoute {
            origins.append(origin)
            return ClipboardRoute(origins.count - 1)
        }
        let held = flavors.map { flavor in
            var type = TypeDescriptor()
            type.mime = flavor.mime
            return ClipboardHeldFlavor(type: type, route: route(.target(flavor.target)))
        }
        let heldFiles = (files?.files ?? []).map { file in
            switch file.kind {
            case .folder, .promised:
                ClipboardHeldFile(
                    name: file.name, type: file.type, kind: file.kind, isImage: false,
                    route: route(.local(file.url, .folder)), contents: nil)
            case .file:
                ClipboardHeldFile(
                    name: file.name, type: file.type, kind: file.kind, isImage: file.type.mime.hasPrefix("image/"),
                    route: route(.local(file.url, .file)), contents: route(.local(file.url, .inline)))
            }
        }
        let lost = files?.lost ?? []
        let source = X11HoldingSource(clipboard: self, generation: generation, holder: holder, origins: origins)
        let isEmpty = held.isEmpty && heldFiles.isEmpty && lost.isEmpty
        return ClipboardHolding(
            glance: ClipboardGlance(isEmpty: isEmpty),
            items: isEmpty ? [] : [.copied(flavors: held, files: heldFiles, lost: lost)], source: source)
    }

    /// Owns the selection with the publication — on a clipboard of one item the plan gives its first item's
    /// flavors, and every item's files — as every target each of its flavors is offered as. Its files are named
    /// as GTK names a copy's (`gdk/gdkcontentserializer.c`, GTK 4.22.4): by `text/uri-list`, and as text by their
    /// paths, one a line; a publication of files holds nothing else (``X11TypeVocabulary/carriesBytesBesideFiles``).
    /// The folder serves those paths before the selection names them, for as long as the publication stands.
    public func publish(
        _ publication: ClipboardPublication, released: @escaping @MainActor @Sendable () -> Void
    ) -> Bool {
        guard !ended else { return false }
        nextPublication += 1
        let id = nextPublication
        let registration = files?.publish(publication)
        let offered = Self.offered(publication, paths: registration?.paths ?? [], atoms: setup.atoms)
        apply(engine.handle(.publish(id: id, concealed: publication.concealed, offered: offered)))
        guard !ended else {
            registration?.withdraw()
            return false
        }
        publications[id] = Standing(publication: publication, released: released, files: registration)
        inbox.send { [weak self] in self?.changed() }
        return true
    }

    /// The targets `publication` is offered as, its files at `paths`: the file list and the paths as text, then each
    /// target of each of its inline flavors.
    nonisolated static func offered(
        _ publication: ClipboardPublication, paths: [[UInt8]], atoms: X11Atoms
    ) -> [X11SelectionEngine.Offered] {
        var offered: [X11SelectionEngine.Offered] = []
        if !paths.isEmpty {
            offered.append(.init(target: atoms.fileList, bytes: X11FileList.list(naming: paths)))
            let text = Data(paths.joined(separator: [UInt8(ascii: "\n")]))
            for target in atoms.targets(offering: X11TypeVocabulary.plainText) {
                offered.append(.init(target: target, bytes: text))
            }
        }
        for item in publication.items {
            for case .inline(let name, let representation) in item.flavors {
                for target in atoms.targets(offering: name) {
                    offered.append(.init(target: target, item: item.index, representation: representation))
                }
            }
        }
        return offered
    }

    /// Sets the owner to None for either withdrawal: X11 keeps nothing beside the owner.
    public func retract(
        servingOffer token: Data, withdrawing withdrawal: ClipboardWithdrawal
    ) -> ClipboardRetraction? {
        guard !ended, let id = engine.standingPublication, publications[id]?.publication.offer == token else {
            return nil
        }
        apply(engine.handle(.retract(id: id)))
        inbox.send { [weak self] in self?.changed() }
        return .cleared
    }

    /// Ends this clipboard as the connection's end would — every read and serve waiting ends, every publication is
    /// released, and every consumer waiting on a paste is refused — and gives the selection up; returns once the
    /// server has taken every request this clipboard sent and every `INCR` transfer has ended, the consumer's
    /// streamed to its end and the owner's read and discarded to theirs, or been cut off by the engine's closing
    /// deadline, or once the connection has ended, and closes the connection without calling `connectionLost`.
    public func close() async {
        guard !ended else { return }
        drain()
        await withCheckedContinuation { continuation in
            closing = continuation
            apply(engine.handle(.close))
        }
        channel.close()
    }

    // MARK: The engine

    private func received(_ packets: [X11Packet]) {
        for packet in packets { apply(engine.handle(.packet(packet))) }
    }

    private func pulled(_ id: Int, _ bytes: Data?) {
        guard !ended else { return }
        apply(engine.handle(.pulled(id: id, bytes)))
    }

    private func lost(_ reason: String) {
        end("The X11 connection ended: \(reason)")
    }

    /// The connection is gone, with every publication and holding: what waits ends, and `connectionLost` hears it
    /// unless a close was under way.
    private func end(_ reason: String) {
        if let closing {
            Self.logger.log(
                .notice, "\(reason, privacy: .public), before the server took what this clipboard sent as it closed")
            closing.resume()
            self.closing = nil
        }
        guard !ended else { return }
        Self.logger.log(.error, "\(reason, privacy: .public)")
        drain()
        connectionLost()
    }

    /// Ends every read and serve this clipboard was asked for and releases every publication, whatever the engine
    /// holds of them: nothing more is published, read or served.
    private func drain() {
        ended = true
        let reads = reads
        self.reads = [:]
        for read in reads.values { read.resume(returning: (.holds(nil, []), engine.generation)) }
        let serves = serves
        self.serves = [:]
        for serve in serves.values {
            serve.spill?.discard()
            serve.continuation.resume(returning: .failure(.ended))
        }
        let publications = publications
        self.publications = [:]
        for standing in publications.values { standing.release() }
    }

    /// Sends `outputs`' requests, then carries out the rest in order; once ended, only what ends a close.
    private func apply(_ outputs: [X11SelectionEngine.Output]) {
        channel.send(
            outputs.compactMap { output in
                if case .request(let request) = output { request } else { nil }
            })
        for output in outputs {
            switch output {
            case .closed:
                closing?.resume()
                closing = nil
            case .failed(let reason):
                channel.close()
                end("The X11 connection is ended: \(reason)")
            case _ where ended, .request:
                break
            case .released(let id):
                publications.removeValue(forKey: id)?.release()
            case .replaced:
                changed()
            case .readEnded(let id, let reading):
                reads.removeValue(forKey: id)?.resume(returning: (reading, engine.generation))
            case .serveChunk(let id, let chunk):
                keep(chunk, of: id)
            case .serveEnded(let id, let served):
                serveEnded(id, served)
            case .pull(let id, let publication, let item, let representation):
                let inbox = inbox
                publications[publication]?.publication.puller.pullBytes(item: item, representation: representation) {
                    [weak self] bytes in
                    inbox.send { self?.pulled(id, bytes) }
                }
            }
        }
        runClock()
    }

    /// Ticks the engine every period while it waits on the clock and the connection serves this clipboard or its
    /// close; stops otherwise.
    private func runClock() {
        guard engine.waitsOnClock, !ended || closing != nil else {
            clock?.cancel()
            clock = nil
            return
        }
        guard clock == nil else { return }
        let period = engine.tickNanoseconds
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: period)
                guard !Task.isCancelled, let self else { return }
                apply(engine.handle(.tick))
            }
        }
    }

    // MARK: Serves

    /// Keeps `chunk` of serve `id`'s `INCR` answer, in memory or in its spill, opened at its first chunk; the engine
    /// reads the next once it is kept.
    private func keep(_ chunk: Data, of id: Int) {
        let inbox = inbox
        if serves[id]?.gathered != nil {
            serves[id]?.gathered?.append(chunk)
            return inbox.send { [weak self] in self?.kept(id, written: true) }
        }
        guard var serve = serves[id] else { return }
        if serve.spill == nil {
            guard let stagingRoot else {
                assertionFailure("a serve of the drag selection that is no file list")
                return fail(id, .readFailed)
            }
            let directory = stagingRoot.url.appendingPathComponent("x11-reads", isDirectory: true)
            do {
                try stagingRoot.createDirectory(at: directory)
                serve.spill = try X11ReadSpill(in: directory)
                Self.logger.log(.notice, "A holding's owner answers by INCR: its chunks go to a spill as they come")
            } catch {
                Self.logger.log(
                    .error, "Cannot spill a copy read by INCR: \(String(describing: error), privacy: .public)")
                return fail(id, .readFailed)
            }
            serves[id] = serve
        }
        serve.spill?.write(chunk) { [weak self] written in
            inbox.send { self?.kept(id, written: written) }
        }
    }

    private func kept(_ id: Int, written: Bool) {
        guard serves[id] != nil else { return }
        guard written else {
            Self.logger.log(.error, "Cannot write a copy read by INCR to its spill")
            return fail(id, .readFailed)
        }
        apply(engine.handle(.taken(id: id)))
    }

    /// Ends serve `id` with `failure`: its spill goes, and the engine reads what its owner still sends and discards it.
    private func fail(_ id: Int, _ failure: X11ServeFailure) {
        guard let serve = serves.removeValue(forKey: id) else { return }
        serve.spill?.discard()
        serve.continuation.resume(returning: .failure(failure))
        apply(engine.handle(.abandon(id: id)))
    }

    private func serveEnded(_ id: Int, _ served: X11SelectionEngine.Served) {
        guard let serve = serves.removeValue(forKey: id) else { return }
        let continuation = serve.continuation
        if case .incremental = served, let gathered = serve.gathered {
            return continuation.resume(returning: .success(gathered))
        }
        if case .incremental = served, let spill = serve.spill {
            let logger = Self.logger
            return spill.finish { bytes in
                logger.log(
                    .notice, "Read \(bytes?.count ?? 0, privacy: .public) bytes by INCR; served from the spill mapped")
                continuation.resume(returning: bytes.map { .success($0) } ?? .failure(.readFailed))
            }
        }
        serve.spill?.discard()
        switch served {
        case .bytes(let bytes): continuation.resume(returning: .success(bytes))
        case .incremental: continuation.resume(returning: .success(Data()))
        case .tooLarge: continuation.resume(returning: .failure(.tooLarge(limitBytes: serve.byteCeiling)))
        case .movedOn: continuation.resume(returning: .failure(.movedOn))
        case .notListed: continuation.resume(returning: .failure(.notListed))
        case .refused: continuation.resume(returning: .failure(.refused))
        case .readFailed: continuation.resume(returning: .failure(.readFailed))
        }
    }

    /// The clipboard moved on: each holding it moved on from hears it, then every observer.
    private func changed() {
        let current = engine.generation
        let movedOn = waitingSources.filter { $0.generation != current }
        waitingSources.removeAll { $0.generation != current }
        for source in movedOn { source.movedOn() }
        observers.removeAll { $0.observation.value == nil }
        for observer in observers where observer.observation.value != nil {
            observer.changed()
        }
    }

    /// The clipboard the connection's closures reach once it is built.
    @MainActor
    private final class Target {
        weak var clipboard: X11SelectionClipboard?
    }

    // MARK: Holdings

    fileprivate var currentGeneration: Int { engine.generation }

    /// `holder`'s `target`, no more than `byteCeiling` bytes of it, an `INCR` answer spilled unless `inMemory`; a
    /// cancelled serve ends at once, and what its owner still sends is read and discarded.
    fileprivate func serve(
        _ holder: X11SelectionEngine.Holder, target: X11Atom, byteCeiling: UInt64, inMemory: Bool = false
    ) async -> Result<Data, X11ServeFailure> {
        nextCall += 1
        let id = nextCall
        let inbox = inbox
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                serves[id] = Serve(
                    continuation: continuation, byteCeiling: byteCeiling, gathered: inMemory ? Data() : nil)
                guard !ended else { return drain() }
                apply(
                    engine.handle(.serve(id: id, holder, target: target, ceiling: Int(clamping: byteCeiling))))
            }
        } onCancel: { [weak self] in
            inbox.send { self?.fail(id, .ended) }
        }
    }

    fileprivate func waitsForMoveOn(_ source: X11HoldingSource) {
        guard !waitingSources.contains(where: { $0 === source }) else { return }
        waitingSources.append(source)
    }

    private final class Observation: ClipboardObservation {}
}

/// What another client's holding of the selection serves, while the clipboard holds it.
@MainActor
private final class X11HoldingSource: ClipboardHoldingSource {
    /// Where the bytes a route names come from.
    enum Origin: Sendable {
        /// A target of the holder's.
        case target(X11Atom)
        /// A file or folder the copy names, served as the storage names it.
        case local(URL, Representation.Storage)
    }

    let generation: Int
    private weak var clipboard: X11SelectionClipboard?
    private let holder: X11SelectionEngine.Holder?
    private let origins: [Origin]
    private var onMovedOn: [@MainActor () -> Void] = []

    init(
        clipboard: X11SelectionClipboard, generation: Int, holder: X11SelectionEngine.Holder?, origins: [Origin]
    ) {
        self.clipboard = clipboard
        self.generation = generation
        self.holder = holder
        self.origins = origins
    }

    /// Whether the clipboard still holds what this holding was read from.
    private var stands: Bool { clipboard?.currentGeneration == generation }

    /// A target is read from the holder through the selection, which fails once the selection has moved on from it; a
    /// file or folder, a file's INLINE bytes included, is served from where it is now, checked off the main actor and
    /// read by the item source serving the pull, as the Mac serves its own copy's
    /// (``ClipboardServedRepresentation/local(_:as:)``).
    func serve(_ route: ClipboardRoute, byteCeiling: UInt64) async throws(ClipboardServeError) -> ClipboardServed {
        guard origins.indices.contains(route.number) else { throw .unavailable }
        switch origins[route.number] {
        case .target(let target):
            guard let clipboard, let holder else { throw .unavailable }
            let served = await clipboard.serve(holder, target: target, byteCeiling: byteCeiling)
            return ClipboardServed(.bytes(try served.mapError(\.clipboardError).get()))
        case .local(let url, let storage):
            return ClipboardServed(try await Self.local(url, as: storage))
        }
    }

    func whenMovedOn(_ handler: @escaping @MainActor () -> Void) {
        guard let clipboard, stands else { return handler() }
        onMovedOn.append(handler)
        clipboard.waitsForMoveOn(self)
    }

    /// The clipboard moved on: every handler waiting hears it, once.
    func movedOn() {
        let handlers = onMovedOn
        onMovedOn = []
        for handler in handlers { handler() }
    }

    private static func local(
        _ url: URL, as storage: Representation.Storage
    ) async throws(ClipboardServeError) -> ClipboardServedRepresentation {
        try await Task.detached { () -> Result<ClipboardServedRepresentation, ClipboardServeError> in
            Result { () throws(ClipboardServeError) in try ClipboardServedRepresentation.local(url, as: storage) }
        }.value.get()
    }
}

/// A weak reference.
private struct Weak<Value: AnyObject> {
    weak var value: Value?

    init(_ value: Value) {
        self.value = value
    }
}
#endif
