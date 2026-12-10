import AppKit
import Foundation
import KernovaClipboardItems
import KernovaFileTree
import KernovaKit
import KernovaSynchronization
import KernovaWire

/// How a holding reaches a file or folder it holds.
enum ClipboardFileReach: Sendable {
    /// At the URL a read named, through the grant that read took, which the holding holds.
    case granted(URL)
    /// Through a security-scoped bookmark a copy's read made, wherever the file or folder has moved since, under
    /// a grant started for each use (docs/research/2026-11-18-pasteboard-file-grants.md).
    case bookmarked(Data)

    /// The file or folder now, and the grant that reaches it, which the caller holds while it reads; nil when a
    /// bookmark no longer resolves.
    func reached(through grants: SandboxFileGrants) -> (url: URL, grant: SandboxFileGrants.Grant?)? {
        switch self {
        case .granted(let url): (url, nil)
        case .bookmarked(let bookmark): grants.reach(bookmark)
        }
    }
}

/// What one read of a pasteboard holds, served by the routes its facts name: the Mac's
/// ``ClipboardHoldingSource``, built by ``ClipboardPasteboardReader``. No byte is read until ``serve(_:byteCeiling:)``.
@MainActor
final class PasteboardHolding: ClipboardHoldingSource {
    /// Where the bytes a route names come from.
    enum Origin: Sendable {
        /// A type of a pasteboard item, read while the pasteboard still holds what was read.
        case pasteboard(item: Int, type: String)
        /// A file's bytes, served INLINE.
        case fileContents(ClipboardFileReach)
        /// A regular file.
        case file(ClipboardFileReach)
        /// A directory.
        case folder(ClipboardFileReach)
        /// A file promise, by its index in ``PasteboardHolding/promises``, called in on its first pull and served
        /// as `storage` names it.
        case promise(Int, Representation.Storage)
        /// A file a promise called in before the pasteboard was read lands, served as `storage` names it.
        case landing(Task<URL, any Error>, Representation.Storage)
        /// Another connection's representation, which a write of this process holds only as that connection's
        /// promise: pulled through `puller` when served, for as long as that offer lasts.
        case upstream(any ClipboardItemPulling, item: Int, representation: Int, Representation.Storage)
    }

    /// The access holding the grants the read took and still held as it ended — a drop's of every file it named, a
    /// copy's of each file it did not bookmark, whether the holding reaches that file by its path or counts it lost —
    /// held while the holding lives. Nil when the read held none.
    let fileAccess: PasteboardFileAccess?
    /// What starts the grant each serve of a bookmarked file or folder is read under.
    private let fileGrants: SandboxFileGrants

    private let origins: [Origin]
    /// The pasteboard ``Origin/pasteboard(item:type:)`` reads, nil when the holding reads none of it.
    private let pasteboard: (any ClipboardReadPasteboard)?
    private let promises: [any FilePromiseReceiving]
    private let promiseDestination: @MainActor () throws -> URL
    private var calledIn: [Int: Task<URL, any Error>] = [:]
    /// The pasteboard the holding was read from, and its generation then, whether or not it serves from it.
    private let readFrom: (pasteboard: any ClipboardReadPasteboard, generation: ClipboardGeneration)
    /// Watches the pasteboard the holding was read from while anything waits for it to move on.
    private var movedOnWatch: ClipboardPasteboardWatch.Observation?
    /// Hear the pasteboard the holding was read from move on from it (``whenMovedOn(_:)``).
    private var onMovedOn: [@MainActor () -> Void] = []

    init(
        origins: [Origin], readFrom pasteboard: any ClipboardReadPasteboard, at generation: ClipboardGeneration,
        servingFrom served: (any ClipboardReadPasteboard)?, promises: [any FilePromiseReceiving] = [],
        promiseDestination: @escaping @MainActor () throws -> URL = { throw ClipboardServeError.unavailable },
        fileAccess: PasteboardFileAccess? = nil, fileGrants: SandboxFileGrants = .shared
    ) {
        self.origins = origins
        self.fileAccess = fileAccess
        self.fileGrants = fileGrants
        self.pasteboard = served
        self.promises = promises
        self.promiseDestination = promiseDestination
        readFrom = (pasteboard, generation)
    }

    /// Whether the pasteboard this holding was read from still holds what it was read from: its generation has not
    /// moved since. The one answer to whether it moved on, for its watch and its serves alike.
    private var standsOnItsPasteboard: Bool {
        readFrom.pasteboard.generation == readFrom.generation
    }

    /// Runs `handler` once, at the first poll of the pasteboard this holding was read from to find it no longer
    /// holds what it was read from (``standsOnItsPasteboard``) — in the watch's
    /// ``ClipboardPasteboardWatch/Turn/standingWrites`` turn, so before any read that poll starts — or at
    /// once when it already does not. The holding watches that pasteboard only while it lives and something waits.
    func whenMovedOn(_ handler: @escaping @MainActor () -> Void) {
        guard standsOnItsPasteboard else { return handler() }
        onMovedOn.append(handler)
        guard movedOnWatch == nil else { return }
        movedOnWatch = ClipboardPasteboardWatch.observe(readFrom.pasteboard, in: .standingWrites) { [weak self] in
            guard let self, !self.standsOnItsPasteboard else { return }
            self.movedOnWatch?.cancel()
            self.movedOnWatch = nil
            let handlers = self.onMovedOn
            self.onMovedOn = []
            for handler in handlers { handler() }
        }
    }

    /// What a write of another publisher of this process holds, built from what it was made from: the pasteboard
    /// holding it is never read, since each read of a promise fires its provider in this process. Every flavor the
    /// write placed is a representation of the far side's offer, promised and pulled through its puller when served
    /// (``Origin/upstream``), for as long as that offer lasts. `pasteboard` holds the write now.
    static func relaying(
        _ publication: ClipboardPublication, on pasteboard: any ClipboardReadPasteboard
    ) -> ClipboardHolding {
        var origins: [Origin] = []
        var items: [ClipboardHeldItem] = []
        for item in publication.items {
            var relayed: [ClipboardHeldRepresentation] = []
            for flavor in item.flavors {
                var representation = item.offered.representations[flavor.representation]
                representation.promised = true
                relayed.append(ClipboardHeldRepresentation(representation, route: ClipboardRoute(origins.count)))
                origins.append(
                    .upstream(
                        publication.puller, item: item.index, representation: flavor.representation,
                        representation.storage))
            }
            items.append(.relayed(relayed))
        }
        let holding = PasteboardHolding(
            origins: origins, readFrom: pasteboard, at: pasteboard.generation, servingFrom: nil)
        let glance = ClipboardGlance(isEmpty: false, marks: ClipboardMarks(concealed: publication.concealed))
        return ClipboardHolding(glance: glance, items: items, source: holding)
    }

    /// Serves what `route` names, reading its bytes now.
    ///
    /// A pasteboard type is read only while the pasteboard still holds what was read, and its bytes, or their absence,
    /// count only if it still does once they are read: its change count only grows, so they are then the copy's. A
    /// pasteboard that moved on ends the serve as that move (``ClipboardServeError/movedOn``). A declared type that
    /// yields no bytes while the copy stands, as while the app copying it is still writing them
    /// (docs/research/2026-12-09-pasteboard-copy-stages.md), is a read that failed. A drop's promise was called in
    /// before its pasteboard was read, and a copy's is called in on its first serve, into a fresh directory from the
    /// reader's `promiseDestination`; every serve of a promised file serves what its call-in wrote, waiting for it as
    /// long as its source takes, or until the task serving it is cancelled. A file's INLINE bytes are read off the
    /// main actor, downloading the file when it is dataless (``DatalessMaterialization/on``); a FILE or FOLDER is read
    /// by the item source serving the pull, under the grant served beside it. A copied file or folder is served from
    /// wherever its bookmark resolves now; one whose bookmark no longer resolves is gone. What another connection
    /// promised is pulled through that connection's puller now. Each is read whole, so the pull holds it to its
    /// ceiling.
    func serve(_ route: ClipboardRoute, byteCeiling _: UInt64) async throws(ClipboardServeError) -> ClipboardServed {
        guard origins.indices.contains(route.number) else { throw .unavailable }
        switch origins[route.number] {
        case .pasteboard(let index, let type):
            guard let pasteboard else { throw .unavailable }
            guard standsOnItsPasteboard else { throw .movedOn }
            let pasteboardItems = pasteboard.items
            let data =
                pasteboardItems.indices.contains(index)
                ? pasteboardItems[index].data(forType: NSPasteboard.PasteboardType(type)) : nil
            guard standsOnItsPasteboard else { throw .movedOn }
            // The item count is part of the generation, so a pasteboard that stands still holds item `index`.
            guard let data else { throw .readFailed }
            return ClipboardServed(.bytes(data))
        case .fileContents(let reach):
            let grants = fileGrants
            let read = await Task.detached { () -> Result<Data, ClipboardServeError> in
                guard let reached = reach.reached(through: grants),
                    (try? reached.url.checkResourceIsReachable()) == true
                else { return .failure(.unavailable) }
                let data = withExtendedLifetime(reached.grant) {
                    DatalessMaterialization.on.during { try? Data(contentsOf: reached.url, options: .mappedIfSafe) }
                }
                return data.map { .success($0) } ?? .failure(.readFailed)
            }.value
            return ClipboardServed(.bytes(try read.get()))
        case .file(let reach):
            return try await Self.served(reach, as: .file, through: fileGrants)
        case .folder(let reach):
            return try await Self.served(reach, as: .folder, through: fileGrants)
        case .promise(let index, let storage):
            return ClipboardServed(try await Self.served(landing: callIn(index), as: storage))
        case .landing(let file, let storage):
            return ClipboardServed(try await Self.served(landing: file, as: storage))
        case .upstream(let puller, let upstreamItem, let upstreamRepresentation, .inline):
            let bytes = await withCheckedContinuation { continuation in
                puller.pullBytes(item: upstreamItem, representation: upstreamRepresentation) {
                    continuation.resume(returning: $0)
                }
            }
            guard let bytes else { throw .unavailable }
            return ClipboardServed(.bytes(bytes))
        case .upstream(let puller, let upstreamItem, let upstreamRepresentation, let storage):
            let landed = await withCheckedContinuation { continuation in
                puller.pullFile(item: upstreamItem, representation: upstreamRepresentation) {
                    continuation.resume(returning: $0)
                }
            }
            guard let landed else { throw .unavailable }
            return ClipboardServed(try Self.served(landed, as: storage))
        }
    }

    /// The file or folder `reach` reaches now, served as `storage` names it under the grant `grants` starts for it,
    /// off the main actor.
    private static func served(
        _ reach: ClipboardFileReach, as storage: Representation.Storage, through grants: SandboxFileGrants
    ) async throws(ClipboardServeError) -> ClipboardServed {
        try await Task.detached { () -> Result<ClipboardServed, ClipboardServeError> in
            guard let reached = reach.reached(through: grants) else { return .failure(.unavailable) }
            return Result { () throws(ClipboardServeError) in
                ClipboardServed(try Self.served(reached.url, as: storage), access: reached.grant)
            }
        }.value.get()
    }

    /// The call-in of promise `index`, started on its first serve: the first file it lands is the item.
    private func callIn(_ index: Int) -> Task<URL, any Error> {
        if let task = calledIn[index] { return task }
        let receiver = promises[index]
        let task: Task<URL, any Error>
        do {
            task = CalledInFilePromise.callIn(receiver, into: try promiseDestination()).files[0].landed
        } catch {
            task = Task { throw error }
        }
        calledIn[index] = task
        return task
    }

    /// The file `landing` lands, once it has, served as `storage` names it: `.readFailed` once the calling task
    /// is cancelled first, which leaves the call-in running for any later serve.
    private static func served(landing: Task<URL, any Error>, as storage: Representation.Storage)
        async throws(ClipboardServeError) -> ClipboardServedRepresentation
    {
        let landed: URL
        do {
            landed = try await value(of: landing)
        } catch {
            throw .readFailed
        }
        return try served(landed, as: storage)
    }

    /// `task`'s value, or `CancellationError` as soon as the calling task is cancelled, `task` running on.
    nonisolated private static func value<Value: Sendable>(of task: Task<Value, any Error>) async throws -> Value {
        let waiter = Locked<(continuation: CheckedContinuation<Value, any Error>?, cancelled: Bool)>((nil, false))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let cancelled = waiter.withLock { waiter -> Bool in
                    if !waiter.cancelled { waiter.continuation = continuation }
                    return waiter.cancelled
                }
                guard !cancelled else { return continuation.resume(throwing: CancellationError()) }
                Task {
                    let result = await task.result
                    waiter.withLock { waiter in
                        defer { waiter.continuation = nil }
                        return waiter.continuation
                    }?.resume(with: result)
                }
            }
        } onCancel: {
            waiter.withLock { waiter in
                waiter.cancelled = true
                defer { waiter.continuation = nil }
                return waiter.continuation
            }?.resume(throwing: CancellationError())
        }
    }

    /// `url` served as `storage` names it, or why it cannot be.
    nonisolated private static func served(_ url: URL, as storage: Representation.Storage) throws(ClipboardServeError)
        -> ClipboardServedRepresentation
    {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey]) else {
            throw .unavailable
        }
        switch storage {
        case .file where values.isRegularFile == true: return .file(url)
        case .folder where values.isDirectory == true: return .folder(url)
        default: throw .readFailed
        }
    }
}
