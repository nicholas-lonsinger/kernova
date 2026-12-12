#if canImport(Darwin) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

import KernovaFileTree

/// The calls into landed content the filesystem makes, each naming an entry by one name in an open directory, or an
/// item's landed root by its absolute path in ``treeRootDirectory``.
protocol FUSEContent {
    /// The status of `name` in `directory`, not following a symlink.
    func status(of name: [UInt8], in directory: Int32) throws(TreeFileSystemError) -> FileStatus
    /// Opens the directory `name` in `directory`, refusing a symlink.
    func openDirectory(_ name: [UInt8], in directory: Int32) throws(TreeFileSystemError) -> Int32
    /// Opens `name` in `directory` for reading, refusing a symlink.
    func openFile(_ name: [UInt8], in directory: Int32) throws(TreeFileSystemError) -> Int32
    /// The names in an open directory, `.` and `..` left out.
    func names(in directory: Int32) throws(TreeFileSystemError) -> [[UInt8]]
    /// The target of the symlink `name` in `directory`.
    func linkTarget(of name: [UInt8], in directory: Int32) throws(TreeFileSystemError) -> [UInt8]
    /// Reads up to `buffer.count` bytes at `offset`, `0` at the end of the file.
    func read(_ descriptor: Int32, into buffer: UnsafeMutableRawBufferPointer, at offset: Int64)
        throws(TreeFileSystemError) -> Int
    /// Closes a descriptor this opened.
    func close(_ descriptor: Int32)
}

extension POSIXTreeFileSystem: FUSEContent {}

/// A file being landed, read as it lands: every byte below the count its pull last advanced to reads as it landed.
public protocol FUSEArrivingFile: Sendable {
    /// Reads up to `buffer.count` bytes at `offset`: how many, 0 at the file's end, nil when the read failed.
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) -> Int?
    /// Closes it; nothing reads it after.
    func close()
}

/// An item of a published offer: the offer's directory name and the item's index in it.
public struct FUSEItem: Hashable, Sendable {
    let offer: [UInt8]
    let index: Int
}

/// An item to publish under its offer: its index in the offer, its name, and its own entry as the offer states it,
/// which its lookups answer before anything of it is pulled.
public struct FUSEPublishedItem: Sendable {
    /// What the item is.
    public enum Kind: Sendable {
        /// A file of exactly `size` bytes: what a pull of it lands is held to that size.
        case file(size: UInt64)
        case folder
    }

    let index: Int
    let name: [UInt8]
    let kind: Kind
    /// The permission bits.
    let mode: UInt32
    let modificationTime: FileTime

    public init(index: Int, name: [UInt8], kind: Kind, mode: UInt32, modificationTime: FileTime) {
        self.index = index
        self.name = name
        self.kind = kind
        self.mode = mode
        self.modificationTime = modificationTime
    }
}

/// One publication's hold on its offer: the filesystem serves an offer while its registration stands.
public struct FUSERegistration: Hashable, Sendable {
    let offer: [UInt8]
    /// Where each item published is served, in the order published: a path relative to the filesystem's root from
    /// the filesystem, an absolute one from its mount.
    public let paths: [[UInt8]]
}

/// A read-only filesystem over offers published into it, moved only by ``handle(_:)``. Its tree:
///
///     /                       d--x------   offers can be reached, not listed
///     /<offer>/               d--x------   one per published offer
///     /<offer>/<i>/           dr-x------   one per item, `i` its index in the offer
///     /<offer>/<i>/<name>     the item, as its offer states it
///
/// An offer stands while the registration ``publish(offer:items:at:)`` gave for it holds it. An item's lookups and
/// attributes are its stated ones, which never change, and nothing is pulled for them. A file is pulled
/// (``Output/pull(_:attempt:version:)``) at its first READ below its size, and read as it lands
/// (``Input/arrived(_:attempt:file:modificationTime:)``, ``Input/advanced(_:attempt:readable:)``): a READ is answered
/// once every byte it asks for has landed, and the one holding its last byte once the pull has landed whole
/// (``Input/ended(_:attempt:path:)``), so no reader finishes a file whose pull then fails. A file's pull is cancelled
/// (``Output/cancel(_:attempt:)``) when its last handle closes before it landed; a later READ pulls it again, held to the
/// version the first pull read. A folder lands whole at its first listing or lookup inside it, which wait for it. Every
/// reply but one an INTERRUPT ends is sent once, and nothing is answered after close.
struct FUSEFileSystem<Content: FUSEContent> {
    /// What moves it.
    enum Input {
        /// A request read from the device, after `FUSE_INIT`.
        case request(FUSEIncoming)
        /// `registration` no longer holds its offer: new lookups of it fail, and what of it still waits on a pull
        /// fails `EIO`; files of it already landed keep reading through their open handles.
        case withdraw(FUSERegistration)
        /// Attempt `attempt` at pulling the file `item` created it, its entry declaring `modificationTime`: `file`,
        /// which the filesystem closes.
        case arrived(FUSEItem, attempt: UInt64, file: any FUSEArrivingFile, modificationTime: FileTime)
        /// Attempt `attempt` at pulling the file `item` landed every byte below `readable`.
        case advanced(FUSEItem, attempt: UInt64, readable: UInt64)
        /// Attempt `attempt` at pulling `item` landed whole at `path`, an absolute path, or failed when nil.
        case ended(FUSEItem, attempt: UInt64, path: [UInt8]?)
        /// The filesystem ends: every request it holds fails `EIO`, and nothing after is answered.
        case close
    }

    /// What it asks for.
    enum Output: Equatable, Sendable {
        /// Write this reply to the device.
        case reply([UInt8])
        /// Pull `item` as attempt `attempt`, a file held to the modification time `version` when one is given, then
        /// send what it does as that attempt's.
        case pull(FUSEItem, attempt: UInt64, version: FileTime?)
        /// Cancel attempt `attempt` at pulling `item`: nothing reads it any more.
        case cancel(FUSEItem, attempt: UInt64)
    }

    /// How long the kernel keeps an item's, or anything below it's, name and attributes: they never change.
    static var itemValidSeconds: UInt64 { 3600 }

    private let content: Content
    private let uid: UInt32
    private let gid: UInt32
    private let mounted: FileTime
    private var nodes: [UInt64: Node]
    private var nextNode: UInt64 = 2
    private var items: [FUSEItem: UInt64] = [:]
    private var handles: [UInt64: Handle] = [:]
    private var nextHandle: UInt64 = 1
    private var nextAttempt: UInt64 = 1
    /// Each request held, by its id.
    private var held: [UInt64: Held] = [:]
    private var closed = false

    /// An empty filesystem whose nodes `uid` and `gid` own, mounted at `mounted`, reading landed content through
    /// `content`.
    init(content: Content, uid: UInt32, gid: UInt32, mounted: FileTime) {
        self.content = content
        self.uid = uid
        self.gid = gid
        self.mounted = mounted
        nodes = [Self.root: Node(parent: Self.root, name: [], kind: .root)]
    }

    private static var root: UInt64 { 1 }

    mutating func handle(_ input: Input) -> [Output] {
        var outputs: [Output] = []
        switch input {
        case .request(let incoming): request(incoming, &outputs)
        case .withdraw(let registration): withdraw(registration, &outputs)
        case .arrived(let item, let attempt, let file, let time): arrived(item, attempt, file, time, &outputs)
        case .advanced(let item, let attempt, let readable): advanced(item, attempt, readable, &outputs)
        case .ended(let item, let attempt, let path): ended(item, attempt, path, &outputs)
        case .close: close(&outputs)
        }
        return outputs
    }

    // MARK: Nodes

    private struct Node {
        var parent: UInt64
        var name: [UInt8]
        var kind: Kind
        var lookups: UInt64 = 0
        var handles = 0
        var linked = true
        var children: [[UInt8]: UInt64] = [:]
        /// What its file handles read, while it has one.
        var reader: Reader?
    }

    private enum Kind {
        case root
        case offer(FileTime)
        case itemDirectory(FileTime)
        /// A published file of `size` bytes, as its offer states it, and its pull.
        case file(FUSEItem, size: UInt64, Stated, Arrival)
        /// A published folder, as its offer states it, and its landing.
        case folder(FUSEItem, Stated, Landing)
        /// An entry below a landed folder.
        case landed(FileStatus)
    }

    /// An item's entry as its offer states it.
    private struct Stated {
        var mode: UInt32
        var time: FileTime
    }

    /// A published file's pull.
    private enum Arrival {
        /// None runs; a READ starts one, held to `version`, the modification time an earlier one read.
        case unpulled(version: FileTime?)
        /// Attempt `attempt` runs: held to `version` once one is read, every byte below `readable` landed.
        case arriving(attempt: UInt64, version: FileTime?, readable: UInt64)
        /// It landed whole at `path`.
        case landed(path: [UInt8])
        case failed
    }

    /// A published folder's landing.
    private enum Landing {
        case unlanded
        case landing(attempt: UInt64)
        case landed(path: [UInt8], FileStatus)
        case failed
    }

    /// What a file node's handles read: a landed file opened through the content, or the file a pull is landing.
    private enum Reader {
        case content(Int32)
        case arriving(any FUSEArrivingFile)
    }

    private enum Handle {
        case file(UInt64)
        case directory(UInt64, [FUSEDirent])
    }

    /// A request waiting on a pull.
    private enum Held {
        /// `READ` of `size` bytes at `offset` of the file `node`.
        case read(node: UInt64, offset: UInt64, size: UInt32)
        /// `OPENDIR` of the folder `node`.
        case opendir(node: UInt64)
        /// `LOOKUP` of `name` in the folder `parent`.
        case lookup(parent: UInt64, name: [UInt8])

        /// The node whose pull it waits on.
        var node: UInt64 {
            switch self {
            case .read(let node, _, _), .opendir(let node): node
            case .lookup(let parent, _): parent
            }
        }
    }

    /// A node for `kind` named `name` in `parent`, unlinked as its parent is.
    private mutating func add(_ kind: Kind, named name: [UInt8], in parent: UInt64) -> UInt64 {
        let id = nextNode
        nextNode += 1
        nodes[id] = Node(parent: parent, name: name, kind: kind, linked: nodes[parent]?.linked ?? false)
        nodes[parent]?.children[name] = id
        return id
    }

    /// The status of an entry below a landed folder.
    private func landedStatus(_ id: UInt64) -> FileStatus? {
        if case .landed(let status) = nodes[id]?.kind { status } else { nil }
    }

    /// Whether `id` is a directory whose entries can be looked up and listed now: a landed folder, or a directory
    /// below one.
    private func isLandedDirectory(_ id: UInt64) -> Bool {
        switch nodes[id]?.kind {
        case .folder(_, _, .landed): true
        case .landed(let status): status.kind == .directory
        default: false
        }
    }

    private func attributes(_ id: UInt64) -> FUSEAttributes? {
        guard let node = nodes[id] else { return nil }
        func directory(_ permissions: UInt32, _ time: FileTime) -> FUSEAttributes {
            FUSEAttributes(node: id, mode: 0o040000 | permissions, size: 0, links: 2, uid: uid, gid: gid, time: time)
        }
        switch node.kind {
        case .root: return directory(0o100, mounted)
        case .offer(let time): return directory(0o100, time)
        case .itemDirectory(let time): return directory(0o500, time)
        case .file(_, let size, let stated, _):
            return FUSEAttributes(
                node: id, mode: 0o100000 | stated.mode & 0o7777, size: size, links: 1, uid: uid, gid: gid,
                time: stated.time)
        case .folder(_, let stated, _): return directory(stated.mode & 0o7777, stated.time)
        case .landed(let status):
            return FUSEAttributes(
                node: id, mode: status.kind.typeBits | status.permissions, size: UInt64(max(status.size, 0)),
                links: status.kind == .directory ? 2 : 1, uid: uid, gid: gid, time: status.modificationTime)
        }
    }

    /// How long the kernel keeps `id`'s name and attributes: the root's and an offer's not at all, so a withdrawn
    /// offer is gone at the next lookup.
    private func validSeconds(_ id: UInt64) -> UInt64 {
        switch nodes[id]?.kind {
        case .root, .offer: 0
        default: Self.itemValidSeconds
        }
    }

    /// `id`'s entry, its lookup counted.
    private mutating func entry(_ id: UInt64) -> FUSEEntry? {
        guard let attributes = attributes(id) else { return nil }
        nodes[id]?.lookups += 1
        return FUSEEntry(attributes: attributes, validSeconds: validSeconds(id))
    }

    /// Drops `id` once nothing names it: its offer withdrawn, no lookup the kernel holds, no handle open.
    private mutating func release(_ id: UInt64) {
        guard id != Self.root, let node = nodes[id], !node.linked, node.lookups == 0, node.handles == 0 else {
            return
        }
        nodes[id] = nil
        close(node.reader)
        if nodes[node.parent]?.children[node.name] == id { nodes[node.parent]?.children[node.name] = nil }
    }

    private func close(_ reader: Reader?) {
        switch reader {
        case .content(let descriptor): content.close(descriptor)
        case .arriving(let file): file.close()
        case nil: break
        }
    }

    // MARK: Landed content

    /// Opens the landed directory `id`: a folder's root by its path, an entry below it one name at a time.
    private func openDirectory(_ id: UInt64) throws(TreeFileSystemError) -> Int32 {
        guard let node = nodes[id] else { throw TreeFileSystemError(code: ESTALE) }
        switch node.kind {
        case .folder(_, _, .landed(let path, _)):
            return try content.openDirectory(path, in: treeRootDirectory)
        case .landed:
            let parent = try openDirectory(node.parent)
            defer { content.close(parent) }
            return try content.openDirectory(node.name, in: parent)
        default:
            throw TreeFileSystemError(code: ENOTDIR)
        }
    }

    /// Runs `body` with the directory `id` is named in and its name there: a landed file's own by its path.
    private func inParent<Result>(
        of id: UInt64, _ body: (Int32, [UInt8]) throws(TreeFileSystemError) -> Result
    ) throws(TreeFileSystemError) -> Result {
        guard let node = nodes[id] else { throw TreeFileSystemError(code: ESTALE) }
        if case .file(_, _, _, .landed(let path)) = node.kind { return try body(treeRootDirectory, path) }
        let parent = try openDirectory(node.parent)
        defer { content.close(parent) }
        return try body(parent, node.name)
    }

    /// The child `name` of the landed directory `id`, given a node with its status, taken once: what landed does not
    /// change.
    private mutating func landedChild(_ name: [UInt8], of id: UInt64, status: FileStatus) -> UInt64 {
        if let child = nodes[id]?.children[name] { return child }
        return add(.landed(status), named: name, in: id)
    }

    // MARK: Requests

    private mutating func request(_ incoming: FUSEIncoming, _ outputs: inout [Output]) {
        let header = incoming.header
        func reply(_ bytes: [UInt8]) { outputs.append(.reply(bytes)) }
        guard !closed else { return }
        switch incoming.request {
        case .initialize:
            reply(FUSEPending<FUSEAnswer.Initialized>(header.unique).error(.protocolError))
        case .lookup(let name):
            lookup(name, in: header.node, FUSEPending(header.unique), &outputs)
        case .forget(let forgets):
            for forget in forgets {
                guard let lookups = nodes[forget.node]?.lookups else { continue }
                nodes[forget.node]?.lookups = lookups - min(forget.count, lookups)
                release(forget.node)
            }
        case .getattr:
            let pending = FUSEPending<FUSEAnswer.Attributes>(header.unique)
            guard let attributes = attributes(header.node) else { return reply(pending.error(.stale)) }
            reply(pending.reply(attributes, validSeconds: validSeconds(header.node)))
        case .readlink:
            reply(readlink(header.node, FUSEPending(header.unique)))
        case .open(let flags):
            reply(open(header.node, flags: flags, FUSEPending(header.unique)))
        case .read(let handle, let offset, let size):
            read(handle, offset: offset, size: size, FUSEPending(header.unique), &outputs)
        case .flush:
            reply(FUSEPending<FUSEAnswer.Empty>(header.unique).reply())
        case .release(let handle), .releasedir(let handle):
            close(handle, FUSEPending(header.unique), &outputs)
        case .opendir:
            openDirectoryHandle(header.node, FUSEPending(header.unique), &outputs)
        case .readdir(let handle, let offset, let size):
            reply(readDirectory(handle, from: offset, size: size, FUSEPending(header.unique)))
        case .statfs:
            reply(FUSEPending<FUSEAnswer.Statistics>(header.unique).reply())
        case .interrupt(let target):
            guard held.removeValue(forKey: target) != nil else { return }
            reply(FUSEPending<FUSEAnswer.Empty>(target).error(.interrupted))
        case .unsupported:
            reply(FUSEPending<FUSEAnswer.Empty>(header.unique).error(.notImplemented))
        }
    }

    private mutating func lookup(
        _ name: [UInt8], in parent: UInt64, _ pending: FUSEPending<FUSEAnswer.Entry>, _ outputs: inout [Output]
    ) {
        func reply(_ bytes: [UInt8]) { outputs.append(.reply(bytes)) }
        guard let node = nodes[parent] else { return reply(pending.error(.stale)) }
        switch node.kind {
        case .root, .offer, .itemDirectory:
            guard let child = node.children[name], nodes[child]?.linked == true else {
                return reply(pending.error(.noEntry))
            }
            reply(entry(child).map(pending.reply) ?? pending.error(.stale))
        case .folder(_, _, .failed):
            reply(pending.error(.inputOutput))
        case .folder(_, _, .unlanded), .folder(_, _, .landing):
            hold(.lookup(parent: parent, name: name), pending.unique, landing: parent, &outputs)
        case .file:
            reply(pending.error(.notDirectory))
        case .folder, .landed:
            guard isLandedDirectory(parent) else { return reply(pending.error(.notDirectory)) }
            if let child = node.children[name] {
                return reply(entry(child).map(pending.reply) ?? pending.error(.stale))
            }
            do throws(TreeFileSystemError) {
                let directory = try openDirectory(parent)
                defer { content.close(directory) }
                let status = try content.status(of: name, in: directory)
                let child = landedChild(name, of: parent, status: status)
                reply(entry(child).map(pending.reply) ?? pending.error(.stale))
            } catch {
                reply(pending.error(FUSEErrno(hostCode: error.code)))
            }
        }
    }

    /// Holds request `unique` as `request` until the folder `id` lands, starting its landing when none runs.
    private mutating func hold(_ request: Held, _ unique: UInt64, landing id: UInt64, _ outputs: inout [Output]) {
        held[unique] = request
        guard case .folder(let item, let stated, .unlanded) = nodes[id]?.kind else { return }
        let attempt = nextAttempt
        nextAttempt += 1
        nodes[id]?.kind = .folder(item, stated, .landing(attempt: attempt))
        outputs.append(.pull(item, attempt: attempt, version: nil))
    }

    private func readlink(_ id: UInt64, _ pending: FUSEPending<FUSEAnswer.Link>) -> [UInt8] {
        guard landedStatus(id)?.kind == .symbolicLink else { return pending.error(.invalid) }
        do throws(TreeFileSystemError) {
            let target = try inParent(of: id) { (directory, name) throws(TreeFileSystemError) -> [UInt8] in
                try content.linkTarget(of: name, in: directory)
            }
            return pending.reply(target)
        } catch {
            return pending.error(FUSEErrno(hostCode: error.code))
        }
    }

    private mutating func open(_ id: UInt64, flags: UInt32, _ pending: FUSEPending<FUSEAnswer.Opened>) -> [UInt8] {
        // Linux's `O_ACCMODE` and `O_RDONLY`: the flags are the guest's.
        guard flags & 3 == 0 else { return pending.error(.readOnly) }
        switch nodes[id]?.kind {
        case .file(_, _, _, .failed):
            return pending.error(.inputOutput)
        case .file(_, _, _, .landed):
            if let failure = openLanded(id) { return pending.error(failure) }
        case .file:
            break
        case .landed(let status) where status.kind == .regular:
            if let failure = openLanded(id) { return pending.error(failure) }
        case .folder:
            return pending.error(.isDirectory)
        case .landed(let status) where status.kind == .directory:
            return pending.error(.isDirectory)
        default:
            return pending.error(.invalid)
        }
        let handle = nextHandle
        nextHandle += 1
        handles[handle] = .file(id)
        nodes[id]?.handles += 1
        return pending.reply(handle: handle, keepsCache: true)
    }

    /// Opens the landed file `id` for its handles to read, unless they read it already; the failure, or nil.
    private mutating func openLanded(_ id: UInt64) -> FUSEErrno? {
        guard nodes[id]?.reader == nil else { return nil }
        do throws(TreeFileSystemError) {
            let file = try inParent(of: id) { (directory, name) throws(TreeFileSystemError) -> Int32 in
                try content.openFile(name, in: directory)
            }
            nodes[id]?.reader = .content(file)
            return nil
        } catch {
            return FUSEErrno(hostCode: error.code)
        }
    }

    private mutating func read(
        _ handle: UInt64, offset: UInt64, size: UInt32, _ pending: FUSEPending<FUSEAnswer.Bytes>,
        _ outputs: inout [Output]
    ) {
        func reply(_ bytes: [UInt8]) { outputs.append(.reply(bytes)) }
        guard case .file(let id) = handles[handle], let node = nodes[id] else { return reply(pending.error(.stale)) }
        switch node.kind {
        case .landed(let status) where status.kind == .regular:
            reply(bytes(of: id, size: UInt64(max(status.size, 0)), offset: offset, count: size, pending))
        case .file(let item, let fileSize, let stated, let arrival):
            guard offset < fileSize else { return reply(pending.reply([])) }
            switch arrival {
            case .failed:
                reply(pending.error(.inputOutput))
            case .landed:
                reply(bytes(of: id, size: fileSize, offset: offset, count: size, pending))
            case .arriving(_, _, let readable):
                guard Self.covers(readable, offset: offset, count: size, of: fileSize) else {
                    held[pending.unique] = .read(node: id, offset: offset, size: size)
                    return
                }
                reply(bytes(of: id, size: fileSize, offset: offset, count: size, pending))
            case .unpulled(let version):
                let attempt = nextAttempt
                nextAttempt += 1
                nodes[id]?.kind = .file(
                    item, size: fileSize, stated, .arriving(attempt: attempt, version: version, readable: 0))
                held[pending.unique] = .read(node: id, offset: offset, size: size)
                outputs.append(.pull(item, attempt: attempt, version: version))
            }
        default:
            reply(pending.error(.stale))
        }
    }

    /// Whether a file of `size` bytes, every byte below `readable` of it landed, answers a READ of `count` bytes at
    /// `offset` before its pull ends: a READ that reaches its last byte waits for the whole file, so a pull failing
    /// after its last chunk — its source changed while read — fails every reader that has not finished.
    private static func covers(_ readable: UInt64, offset: UInt64, count: UInt32, of size: UInt64) -> Bool {
        let end = min(offset + UInt64(count), size)
        return end < size && readable >= end
    }

    /// The reply to a READ of `count` bytes at `offset` of the file `id`, which reads `size` bytes in all: its bytes,
    /// or `EIO` for fewer than the size covers there — fewer would end the file early for the reader, with no error.
    private func bytes(
        of id: UInt64, size: UInt64, offset: UInt64, count: UInt32, _ pending: FUSEPending<FUSEAnswer.Bytes>
    ) -> [UInt8] {
        guard offset < size else { return pending.reply([]) }
        let length = Int(min(UInt64(count), size - offset))
        var bytes = [UInt8](repeating: 0, count: length)
        var filled = 0
        var failure: FUSEErrno?
        bytes.withUnsafeMutableBytes { buffer in
            while filled < length {
                let piece = UnsafeMutableRawBufferPointer(rebasing: buffer[filled...])
                let at = offset + UInt64(filled)
                switch nodes[id]?.reader {
                case .content(let descriptor):
                    do throws(TreeFileSystemError) {
                        let got = try content.read(descriptor, into: piece, at: Int64(at))
                        guard got > 0 else { return }
                        filled += got
                    } catch {
                        failure = FUSEErrno(hostCode: error.code)
                        return
                    }
                case .arriving(let file):
                    guard let got = file.read(into: piece, at: at) else {
                        failure = .inputOutput
                        return
                    }
                    guard got > 0 else { return }
                    filled += got
                case nil:
                    failure = .stale
                    return
                }
            }
        }
        if let failure { return pending.error(failure) }
        guard filled == length else { return pending.error(.inputOutput) }
        return pending.reply(bytes)
    }

    private mutating func close(_ handle: UInt64, _ pending: FUSEPending<FUSEAnswer.Empty>, _ outputs: inout [Output]) {
        let id: UInt64
        switch handles.removeValue(forKey: handle) {
        case .file(let node): id = node
        case .directory(let node, _): id = node
        case nil: return outputs.append(.reply(pending.error(.stale)))
        }
        nodes[id]?.handles -= 1
        if nodes[id]?.handles == 0 {
            close(nodes[id]?.reader)
            nodes[id]?.reader = nil
            if case .file(let item, let size, let stated, .arriving(let attempt, let version, _)) = nodes[id]?.kind {
                // Nothing reads the file any more: its pull stops, and what it read so far stays its version.
                nodes[id]?.kind = .file(item, size: size, stated, .unpulled(version: version))
                outputs.append(.cancel(item, attempt: attempt))
                fail({ $0.node == id }, &outputs)
            }
        }
        release(id)
        outputs.append(.reply(pending.reply()))
    }

    private mutating func openDirectoryHandle(
        _ id: UInt64, _ pending: FUSEPending<FUSEAnswer.Opened>, _ outputs: inout [Output]
    ) {
        func reply(_ bytes: [UInt8]) { outputs.append(.reply(bytes)) }
        guard let node = nodes[id] else { return reply(pending.error(.stale)) }
        func dirent(_ node: UInt64, _ name: [UInt8]) -> FUSEDirent {
            FUSEDirent(node: node, cookie: 0, type: (attributes(node)?.mode ?? 0o040000) >> 12, name: name)
        }
        var entries = [dirent(id, [0x2E]), dirent(node.parent, [0x2E, 0x2E])]
        switch node.kind {
        case .root, .offer:
            return reply(pending.error(.accessDenied))
        case .itemDirectory:
            for (name, child) in node.children where nodes[child]?.linked == true {
                let type: UInt32
                switch nodes[child]?.kind {
                case .file: type = 0o10
                case .folder: type = 0o04
                default: continue
                }
                entries.append(FUSEDirent(node: child, cookie: 0, type: type, name: name))
            }
        case .file:
            return reply(pending.error(.notDirectory))
        case .folder(_, _, .failed):
            return reply(pending.error(.inputOutput))
        case .folder(_, _, .unlanded), .folder(_, _, .landing):
            return hold(.opendir(node: id), pending.unique, landing: id, &outputs)
        case .folder, .landed:
            guard isLandedDirectory(id) else { return reply(pending.error(.notDirectory)) }
            do throws(TreeFileSystemError) {
                let directory = try openDirectory(id)
                defer { content.close(directory) }
                for name in try content.names(in: directory).sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                    let status: FileStatus
                    do throws(TreeFileSystemError) {
                        status = try content.status(of: name, in: directory)
                    } catch  where error.code == ENOENT {
                        continue
                    }
                    let child = landedChild(name, of: id, status: status)
                    entries.append(FUSEDirent(node: child, cookie: 0, type: status.kind.typeBits >> 12, name: name))
                }
            } catch {
                return reply(pending.error(FUSEErrno(hostCode: error.code)))
            }
        }
        for index in entries.indices { entries[index].cookie = UInt64(index + 1) }
        let handle = nextHandle
        nextHandle += 1
        handles[handle] = .directory(id, entries)
        nodes[id]?.handles += 1
        reply(pending.reply(handle: handle, keepsCache: false))
    }

    private func readDirectory(
        _ handle: UInt64, from offset: UInt64, size: UInt32, _ pending: FUSEPending<FUSEAnswer.Listing>
    ) -> [UInt8] {
        guard case .directory(_, let entries) = handles[handle] else { return pending.error(.stale) }
        var listed: [FUSEDirent] = []
        var used = 0
        for entry in entries.dropFirst(Int(min(offset, UInt64(entries.count)))) {
            guard used + entry.encodedSize <= Int(size) else { break }
            used += entry.encodedSize
            listed.append(entry)
        }
        return pending.reply(listed)
    }

    // MARK: Held requests

    /// Answers every held request `matching` says `EIO`.
    private mutating func fail(_ matching: (Held) -> Bool, _ outputs: inout [Output]) {
        for (unique, request) in held.sorted(by: { $0.key < $1.key }) where matching(request) {
            held[unique] = nil
            outputs.append(.reply(FUSEPending<FUSEAnswer.Empty>(unique).error(.inputOutput)))
        }
    }

    /// Answers each READ held on the file `id` that it now answers, oldest first.
    private mutating func answerReads(of id: UInt64, _ outputs: inout [Output]) {
        guard case .file(_, let size, _, let arrival) = nodes[id]?.kind else { return }
        for (unique, request) in held.sorted(by: { $0.key < $1.key }) {
            guard case .read(id, let offset, let count) = request else { continue }
            switch arrival {
            case .arriving(_, _, let readable) where !Self.covers(readable, offset: offset, count: count, of: size):
                continue
            case .arriving, .landed:
                held[unique] = nil
                outputs.append(.reply(bytes(of: id, size: size, offset: offset, count: count, FUSEPending(unique))))
            case .unpulled, .failed:
                continue
            }
        }
    }

    // MARK: Offers and pulls

    /// Publishes `published`, items of distinct indexes, under `offer` at `time`, and returns the registration holding
    /// it, with each item's path; nil once closed. An offer is published once: nil, too, while it stands.
    mutating func publish(offer: [UInt8], items published: [FUSEPublishedItem], at time: FileTime) -> FUSERegistration?
    {
        guard !closed else { return nil }
        guard nodes[Self.root]?.children[offer] == nil else {
            assertionFailure("an offer published while it stands")
            return nil
        }
        let offerNode = add(.offer(time), named: offer, in: Self.root)
        var paths: [[UInt8]] = []
        for entry in published {
            let item = FUSEItem(offer: offer, index: entry.index)
            let directoryName = Array(String(entry.index).utf8)
            let directory = add(.itemDirectory(time), named: directoryName, in: offerNode)
            let stated = Stated(mode: entry.mode, time: entry.modificationTime)
            let kind: Kind
            switch entry.kind {
            case .file(let size): kind = .file(item, size: size, stated, .unpulled(version: nil))
            case .folder: kind = .folder(item, stated, .unlanded)
            }
            items[item] = add(kind, named: entry.name, in: directory)
            paths.append(offer + [0x2F] + directoryName + [0x2F] + entry.name)
        }
        return FUSERegistration(offer: offer, paths: paths)
    }

    private mutating func withdraw(_ registration: FUSERegistration, _ outputs: inout [Output]) {
        guard let offerNode = nodes[Self.root]?.children.removeValue(forKey: registration.offer) else { return }
        var unlinked: [UInt64] = []
        var pending = [offerNode]
        while let id = pending.popLast() {
            guard let node = nodes[id] else { continue }
            nodes[id]?.linked = false
            switch node.kind {
            case .file(let item, let size, let stated, .arriving), .file(let item, let size, let stated, .unpulled):
                // Its pull ends with the offer: a file still landing is read no further.
                items[item] = nil
                nodes[id]?.kind = .file(item, size: size, stated, .failed)
                if case .arriving = nodes[id]?.reader {
                    close(nodes[id]?.reader)
                    nodes[id]?.reader = nil
                }
            case .file(let item, _, _, _):
                items[item] = nil
            case .folder(let item, let stated, .landing), .folder(let item, let stated, .unlanded):
                items[item] = nil
                nodes[id]?.kind = .folder(item, stated, .failed)
            case .folder(let item, _, _):
                items[item] = nil
            default:
                break
            }
            unlinked.append(id)
            pending += node.children.values
        }
        let failing = Set(unlinked)
        fail({ failing.contains($0.node) }, &outputs)
        for id in unlinked.reversed() { release(id) }
    }

    private mutating func arrived(
        _ item: FUSEItem, _ attempt: UInt64, _ file: any FUSEArrivingFile, _ time: FileTime, _ outputs: inout [Output]
    ) {
        guard !closed, let id = items[item],
            case .file(_, let size, let stated, .arriving(attempt, let version, let readable)) = nodes[id]?.kind,
            nodes[id]?.reader == nil
        else { return file.close() }
        nodes[id]?.reader = .arriving(file)
        // The first pull read pins the file's version: a later one is held to it, so what the page cache kept of
        // this one and what that one lands are one file.
        nodes[id]?.kind = .file(
            item, size: size, stated, .arriving(attempt: attempt, version: version ?? time, readable: readable))
        answerReads(of: id, &outputs)
    }

    private mutating func advanced(_ item: FUSEItem, _ attempt: UInt64, _ readable: UInt64, _ outputs: inout [Output]) {
        guard !closed, let id = items[item],
            case .file(_, let size, let stated, .arriving(attempt, let version, _)) = nodes[id]?.kind,
            nodes[id]?.reader != nil
        else { return }
        nodes[id]?.kind = .file(
            item, size: size, stated, .arriving(attempt: attempt, version: version, readable: min(readable, size)))
        answerReads(of: id, &outputs)
    }

    private mutating func ended(_ item: FUSEItem, _ attempt: UInt64, _ path: [UInt8]?, _ outputs: inout [Output]) {
        guard !closed, let id = items[item] else { return }
        switch nodes[id]?.kind {
        case .file(_, let size, let stated, .arriving(attempt, _, _)):
            if let path {
                nodes[id]?.kind = .file(item, size: size, stated, .landed(path: path))
                guard nodes[id]?.handles ?? 0 > 0 else { return }
                // A file that landed before it was handed over is opened by its path for the handles waiting on it.
                if openLanded(id) == nil { return answerReads(of: id, &outputs) }
            }
            nodes[id]?.kind = .file(item, size: size, stated, .failed)
            close(nodes[id]?.reader)
            nodes[id]?.reader = nil
            fail({ $0.node == id }, &outputs)
        case .folder(_, let stated, .landing(attempt)):
            var landing = Landing.failed
            if let path, let status = try? content.status(of: path, in: treeRootDirectory), status.kind == .directory {
                landing = .landed(path: path, status)
            }
            nodes[id]?.kind = .folder(item, stated, landing)
            for (unique, request) in held.sorted(by: { $0.key < $1.key }) where request.node == id {
                held[unique] = nil
                switch request {
                case .opendir: openDirectoryHandle(id, FUSEPending(unique), &outputs)
                case .lookup(_, let name): lookup(name, in: id, FUSEPending(unique), &outputs)
                case .read: break
                }
            }
        default:
            return
        }
    }

    private mutating func close(_ outputs: inout [Output]) {
        guard !closed else { return }
        closed = true
        fail({ _ in true }, &outputs)
        for (id, node) in nodes where node.reader != nil {
            close(node.reader)
            nodes[id]?.reader = nil
        }
    }
}

extension FUSEFileSystem: Sendable where Content: Sendable {}

extension FileKind {
    /// The type bits of `st_mode` for an entry of this kind, the same on every POSIX system.
    var typeBits: UInt32 {
        switch self {
        case .regular: 0o100000
        case .directory: 0o040000
        case .symbolicLink: 0o120000
        case .fifo: 0o010000
        case .characterDevice: 0o020000
        case .blockDevice: 0o060000
        case .socket: 0o140000
        case .other: 0
        }
    }
}
#endif
