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

/// An item of a published offer: the offer's directory name and the item's index in it.
struct FUSEItem: Hashable, Sendable {
    let offer: [UInt8]
    let index: Int
}

/// An item to publish under its offer: its index in the offer, its name, and whether it is a folder.
public struct FUSEPublishedItem: Sendable {
    let index: Int
    let name: [UInt8]
    let isFolder: Bool

    public init(index: Int, name: [UInt8], isFolder: Bool) {
        self.index = index
        self.name = name
        self.isFolder = isFolder
    }
}

/// One publication's hold on its offer: the filesystem serves an offer while any registration of it stands.
public struct FUSERegistration: Hashable, Sendable {
    let id: UInt64
    /// Where each item published is served, in the order published: a path relative to the filesystem's root from
    /// the filesystem, an absolute one from its mount.
    public let paths: [[UInt8]]
}

/// A read-only filesystem over offers published into it, moved only by ``handle(_:)``. Its tree:
///
///     /                       d--x------   offers can be reached, not listed
///     /<offer>/               d--x------   one per published offer
///     /<offer>/<i>/           dr-x------   one per item, `i` its index in the offer
///     /<offer>/<i>/<name>     the item, landed whole before its first lookup is answered
///
/// An offer stands while a registration ``publish(offer:items:at:)`` gave holds it. The first lookup of an item asks for
/// it to land (``Output/land(_:)``) and is answered once it has (``Input/landed(_:path:)``): with the landed file's or
/// folder's own attributes, which never change after, and below a landed folder, what is in it. Every reply but one an
/// INTERRUPT ends is sent once, and nothing is answered after close.
struct FUSEFileSystem<Content: FUSEContent> {
    /// What moves it.
    enum Input {
        /// A request read from the device, after `FUSE_INIT`.
        case request(FUSEIncoming)
        /// `registration` no longer holds its offer; once none does, new lookups of it fail, and its items still
        /// landing fail `EIO`.
        case withdraw(FUSERegistration)
        /// What `item` landed at, an absolute path, or nil when it failed.
        case landed(FUSEItem, path: [UInt8]?)
        /// The filesystem ends: every request it holds fails `EIO`, and nothing after is answered.
        case close
    }

    /// What it asks for.
    enum Output: Equatable, Sendable {
        /// Write this reply to the device.
        case reply([UInt8])
        /// Land `item`, then send ``Input/landed(_:path:)``.
        case land(FUSEItem)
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
    /// Each held `LOOKUP`, by its request, and the item node it waits on.
    private var held: [UInt64: UInt64] = [:]
    /// The offer each standing registration holds, by its id.
    private var registrations: [UInt64: [UInt8]] = [:]
    private var nextRegistration: UInt64 = 1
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
        case .landed(let item, let path): landed(item, path, &outputs)
        case .close: close(&outputs)
        }
        return outputs
    }

    // MARK: Nodes

    private struct Node: Sendable {
        var parent: UInt64
        var name: [UInt8]
        var kind: Kind
        var lookups: UInt64 = 0
        var handles = 0
        var linked = true
        var children: [[UInt8]: UInt64] = [:]
        /// The open landed file its file handles read, while it has one.
        var file: Int32?
    }

    private enum Kind: Sendable {
        case root
        case offer(FileTime)
        case itemDirectory(FileTime)
        case item(FUSEItem, isFolder: Bool, FileTime, Landing)
        /// An entry below a landed folder.
        case landed(FileStatus)
    }

    private enum Landing: Sendable {
        case unlanded
        case landing
        case landed(path: [UInt8], FileStatus)
        case failed
    }

    private enum Handle: Sendable {
        case file(UInt64)
        case directory(UInt64, [FUSEDirent])
    }

    /// A node for `kind` named `name` in `parent`, unlinked as its parent is.
    private mutating func add(_ kind: Kind, named name: [UInt8], in parent: UInt64) -> UInt64 {
        let id = nextNode
        nextNode += 1
        nodes[id] = Node(parent: parent, name: name, kind: kind, linked: nodes[parent]?.linked ?? false)
        nodes[parent]?.children[name] = id
        return id
    }

    /// The landed status of `id`: an item once it has landed, or an entry below one.
    private func landedStatus(_ id: UInt64) -> FileStatus? {
        switch nodes[id]?.kind {
        case .item(_, _, _, .landed(_, let status)), .landed(let status): status
        default: nil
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
        case .item(_, _, _, .landed(_, let status)), .landed(let status):
            return FUSEAttributes(
                node: id, mode: status.kind.typeBits | status.permissions, size: UInt64(max(status.size, 0)),
                links: status.kind == .directory ? 2 : 1, uid: uid, gid: gid, time: status.modificationTime)
        case .item: return nil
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
        if let file = node.file { content.close(file) }
        if case .item(let item, _, _, _) = node.kind, items[item] == id { items[item] = nil }
        if nodes[node.parent]?.children[node.name] == id { nodes[node.parent]?.children[node.name] = nil }
    }

    // MARK: Landed content

    /// Opens the landed directory `id`: an item's root by its path, an entry below it one name at a time.
    private func openDirectory(_ id: UInt64) throws(TreeFileSystemError) -> Int32 {
        guard let node = nodes[id] else { throw TreeFileSystemError(code: ESTALE) }
        switch node.kind {
        case .item(_, _, _, .landed(let path, _)):
            return try content.openDirectory(path, in: treeRootDirectory)
        case .landed:
            let parent = try openDirectory(node.parent)
            defer { content.close(parent) }
            return try content.openDirectory(node.name, in: parent)
        default:
            throw TreeFileSystemError(code: ENOTDIR)
        }
    }

    /// Runs `body` with the directory `id` is named in and its name there: an item's root in ``treeRootDirectory``
    /// by its path.
    private func inParent<Result>(
        of id: UInt64, _ body: (Int32, [UInt8]) throws(TreeFileSystemError) -> Result
    ) throws(TreeFileSystemError) -> Result {
        guard let node = nodes[id] else { throw TreeFileSystemError(code: ESTALE) }
        if case .item(_, _, _, .landed(let path, _)) = node.kind { return try body(treeRootDirectory, path) }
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
            reply(read(handle, offset: offset, size: size, FUSEPending(header.unique)))
        case .flush:
            reply(FUSEPending<FUSEAnswer.Empty>(header.unique).reply())
        case .release(let handle), .releasedir(let handle):
            reply(close(handle, FUSEPending(header.unique)))
        case .opendir:
            reply(openDirectoryHandle(header.node, FUSEPending(header.unique)))
        case .readdir(let handle, let offset, let size):
            reply(readDirectory(handle, from: offset, size: size, FUSEPending(header.unique)))
        case .statfs:
            reply(FUSEPending<FUSEAnswer.Statistics>(header.unique).reply())
        case .interrupt(let target):
            guard held.removeValue(forKey: target) != nil else { return }
            reply(FUSEPending<FUSEAnswer.Entry>(target).error(.interrupted))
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
            guard case .item(let item, let isFolder, let time, let landing) = nodes[child]?.kind else {
                return reply(entry(child).map(pending.reply) ?? pending.error(.stale))
            }
            switch landing {
            case .unlanded:
                nodes[child]?.kind = .item(item, isFolder: isFolder, time, .landing)
                held[pending.unique] = child
                outputs.append(.land(item))
            case .landing:
                held[pending.unique] = child
            case .landed:
                reply(entry(child).map(pending.reply) ?? pending.error(.stale))
            case .failed:
                reply(pending.error(.inputOutput))
            }
        case .item, .landed:
            guard landedStatus(parent)?.kind == .directory else { return reply(pending.error(.notDirectory)) }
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
        switch landedStatus(id)?.kind {
        case .regular: break
        case .directory: return pending.error(.isDirectory)
        default: return pending.error(.invalid)
        }
        if nodes[id]?.file == nil {
            do throws(TreeFileSystemError) {
                let file = try inParent(of: id) { (directory, name) throws(TreeFileSystemError) -> Int32 in
                    try content.openFile(name, in: directory)
                }
                nodes[id]?.file = file
            } catch {
                return pending.error(FUSEErrno(hostCode: error.code))
            }
        }
        let handle = nextHandle
        nextHandle += 1
        handles[handle] = .file(id)
        nodes[id]?.handles += 1
        return pending.reply(handle: handle, keepsCache: true)
    }

    private func read(_ handle: UInt64, offset: UInt64, size: UInt32, _ pending: FUSEPending<FUSEAnswer.Bytes>)
        -> [UInt8]
    {
        guard case .file(let id) = handles[handle], let file = nodes[id]?.file, let status = landedStatus(id) else {
            return pending.error(.stale)
        }
        let length = UInt64(max(status.size, 0))
        guard offset < length else { return pending.reply([]) }
        let count = Int(min(UInt64(size), length - offset))
        var bytes = [UInt8](repeating: 0, count: count)
        var filled = 0
        var failure: TreeFileSystemError?
        bytes.withUnsafeMutableBytes { buffer in
            while filled < count {
                do throws(TreeFileSystemError) {
                    let got = try content.read(
                        file, into: UnsafeMutableRawBufferPointer(rebasing: buffer[filled...]),
                        at: Int64(offset) + Int64(filled))
                    guard got > 0 else { return }
                    filled += got
                } catch {
                    failure = error
                    return
                }
            }
        }
        if let failure { return pending.error(FUSEErrno(hostCode: failure.code)) }
        // Fewer bytes than the size given out would end the file early for the reader, with no error.
        guard filled == count else { return pending.error(.inputOutput) }
        return pending.reply(bytes)
    }

    private mutating func close(_ handle: UInt64, _ pending: FUSEPending<FUSEAnswer.Empty>) -> [UInt8] {
        let id: UInt64
        switch handles.removeValue(forKey: handle) {
        case .file(let node): id = node
        case .directory(let node, _): id = node
        case nil: return pending.error(.stale)
        }
        nodes[id]?.handles -= 1
        if nodes[id]?.handles == 0, let file = nodes[id]?.file {
            content.close(file)
            nodes[id]?.file = nil
        }
        release(id)
        return pending.reply()
    }

    private mutating func openDirectoryHandle(_ id: UInt64, _ pending: FUSEPending<FUSEAnswer.Opened>) -> [UInt8] {
        guard let node = nodes[id] else { return pending.error(.stale) }
        func dirent(_ node: UInt64, _ name: [UInt8]) -> FUSEDirent {
            FUSEDirent(node: node, cookie: 0, type: (attributes(node)?.mode ?? 0o040000) >> 12, name: name)
        }
        var entries = [dirent(id, [0x2E]), dirent(node.parent, [0x2E, 0x2E])]
        switch node.kind {
        case .root, .offer:
            return pending.error(.accessDenied)
        case .itemDirectory:
            for (name, child) in node.children where nodes[child]?.linked == true {
                guard case .item(_, let isFolder, _, _) = nodes[child]?.kind else { continue }
                entries.append(FUSEDirent(node: child, cookie: 0, type: isFolder ? 0o04 : 0o10, name: name))
            }
        case .item, .landed:
            guard landedStatus(id)?.kind == .directory else { return pending.error(.notDirectory) }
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
                return pending.error(FUSEErrno(hostCode: error.code))
            }
        }
        for index in entries.indices { entries[index].cookie = UInt64(index + 1) }
        let handle = nextHandle
        nextHandle += 1
        handles[handle] = .directory(id, entries)
        nodes[id]?.handles += 1
        return pending.reply(handle: handle, keepsCache: false)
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

    // MARK: Offers

    /// Publishes `published` under `offer` at `time`, beside what a standing registration of it already serves, and
    /// returns the registration holding it, with each item's path; nil once closed.
    mutating func publish(offer: [UInt8], items published: [FUSEPublishedItem], at time: FileTime) -> FUSERegistration?
    {
        guard !closed else { return nil }
        let offerNode = nodes[Self.root]?.children[offer] ?? add(.offer(time), named: offer, in: Self.root)
        var paths: [[UInt8]] = []
        for entry in published {
            let item = FUSEItem(offer: offer, index: entry.index)
            let directoryName = Array(String(entry.index).utf8)
            if items[item] == nil {
                let directory = add(.itemDirectory(time), named: directoryName, in: offerNode)
                items[item] = add(
                    .item(item, isFolder: entry.isFolder, time, .unlanded), named: entry.name, in: directory)
            }
            guard let id = items[item], let name = nodes[id]?.name else { continue }
            paths.append(offer + [0x2F] + directoryName + [0x2F] + name)
        }
        let id = nextRegistration
        nextRegistration += 1
        registrations[id] = offer
        return FUSERegistration(id: id, paths: paths)
    }

    private mutating func withdraw(_ registration: FUSERegistration, _ outputs: inout [Output]) {
        guard let offer = registrations.removeValue(forKey: registration.id),
            !registrations.values.contains(offer),
            let offerNode = nodes[Self.root]?.children.removeValue(forKey: offer)
        else { return }
        var unlinked: [UInt64] = []
        var pending = [offerNode]
        while let id = pending.popLast() {
            guard let node = nodes[id] else { continue }
            nodes[id]?.linked = false
            if case .item(let item, _, _, _) = node.kind { items[item] = nil }
            unlinked.append(id)
            pending += node.children.values
        }
        let failing = Set(unlinked)
        for (unique, item) in held where failing.contains(item) {
            held[unique] = nil
            outputs.append(.reply(FUSEPending<FUSEAnswer.Entry>(unique).error(.inputOutput)))
        }
        for id in unlinked.reversed() { release(id) }
    }

    private mutating func landed(_ item: FUSEItem, _ path: [UInt8]?, _ outputs: inout [Output]) {
        guard let id = items[item], case .item(_, let isFolder, let time, .landing) = nodes[id]?.kind else { return }
        var landing = Landing.failed
        if let path, let status = try? content.status(of: path, in: treeRootDirectory),
            status.kind == (isFolder ? .directory : .regular)
        {
            landing = .landed(path: path, status)
        }
        nodes[id]?.kind = .item(item, isFolder: isFolder, time, landing)
        for (unique, waiting) in held where waiting == id {
            held[unique] = nil
            let pending = FUSEPending<FUSEAnswer.Entry>(unique)
            outputs.append(.reply(entry(id).map(pending.reply) ?? pending.error(.inputOutput)))
        }
    }

    private mutating func close(_ outputs: inout [Output]) {
        guard !closed else { return }
        closed = true
        for unique in held.keys.sorted() {
            outputs.append(.reply(FUSEPending<FUSEAnswer.Entry>(unique).error(.inputOutput)))
        }
        held = [:]
        for (id, node) in nodes {
            guard let file = node.file else { continue }
            content.close(file)
            nodes[id]?.file = nil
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
