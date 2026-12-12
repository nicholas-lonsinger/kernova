#if canImport(Darwin) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import KernovaFileTree
import Testing

@testable import KernovaFUSE

/// A model kernel and a model clipboard drive the filesystem through thousands of walks of seeded random choices,
/// each within its scenario's budget of requests: lookups, attribute reads, opens and reads at several offsets,
/// listings in batches of several sizes, forgets, interrupts of held lookups and releases, interleaved with
/// publications of an offer, again while it stands, withdrawals of each, landings that land or fail, and close, then a
/// few of every input after it. The kernel model keeps the kernel's own rules: it names only nodes it holds, looks a
/// name up only while it holds none of it, and holds a node while anything below it or open on it is held. The model
/// content may read in short pieces, and may hold fewer bytes than its size says. It asserts:
///
/// - (a) every READ returns the model file's bytes at its offset, or `EIO` where the file holds fewer bytes than its
///   size, and every size given out is the model file's, for the offer the node was looked up in; no node id ever
///   names two entries;
/// - (b) every request but FORGET and INTERRUPT gets exactly one reply, a held lookup at the landing, the last
///   withdrawal of its offer, its INTERRUPT or close, and nothing is answered twice, or at all after close;
/// - (c) a landing starts only from the first lookup of an item, never from listing, attributes or opening;
/// - (d) a listing read in batches of any size names each entry once, as the model holds it;
/// - (e) an offer is served, at the paths each of its publications returned, while any of them stands.
@Suite("The FUSE filesystem's simulation")
struct FUSEFileSystemSimulationTests {
    @Test("A file's bytes and size, across withdrawal, interrupts and a failed landing")
    func oneFile() {
        explore(
            Scenario(
                offers: [Offer(name: "A", items: [Item(index: 0, name: "a", isFolder: false, staging: "/s/A/0/a")])],
                budget: 12,
                content: [
                    "/s/A/0/a": .file(size: 9_000, seed: 1)
                ]))
    }

    @Test("A folder's listing, its entries' attributes and bytes, and a symlink")
    func folder() {
        explore(
            Scenario(
                offers: [Offer(name: "A", items: [Item(index: 0, name: "d", isFolder: true, staging: "/s/A/0/d")])],
                budget: 14,
                content: [
                    // Entries of 32 and 40 bytes: a batch of 100 holds `.` and `..`, then has room for the 32-byte
                    // entry after the 40-byte one that comes next, and not for that one.
                    "/s/A/0/d": .directory(["x", "l", "s", "a-name-of-16-byt"]),
                    "/s/A/0/d/a-name-of-16-byt": .file(size: 70, seed: 8),
                    "/s/A/0/d/x": .file(size: 5_000, seed: 2),
                    "/s/A/0/d/l": .symlink("x"),
                    "/s/A/0/d/s": .directory(["y"]),
                    "/s/A/0/d/s/y": .file(size: 10, seed: 3),
                ]))
    }

    @Test("A later offer of the same name never serves an earlier one's bytes")
    func twoOffers() {
        explore(
            Scenario(
                offers: [
                    Offer(name: "A", items: [Item(index: 0, name: "a", isFolder: false, staging: "/s/A/0/a")]),
                    Offer(name: "B", items: [Item(index: 0, name: "a", isFolder: false, staging: "/s/B/0/a")]),
                ],
                budget: 12, probes: false,
                content: [
                    "/s/A/0/a": .file(size: 5_000, seed: 4),
                    "/s/B/0/a": .file(size: 300, seed: 5),
                ]))
    }

    @Test("A file read in short pieces, and one holding fewer bytes than its size")
    func shortReads() {
        explore(
            Scenario(
                offers: [
                    Offer(
                        name: "A",
                        items: [
                            Item(index: 0, name: "a", isFolder: false, staging: "/s/A/0/a"),
                            Item(index: 1, name: "t", isFolder: false, staging: "/s/A/1/t"),
                        ])
                ],
                budget: 12, probes: false, readLimit: 1_000,
                content: [
                    "/s/A/0/a": .file(size: 9_000, seed: 9),
                    "/s/A/1/t": .truncated(size: 6_000, seed: 10, stored: 5_000),
                ]))
    }

    @Test("Two items of one offer land and fail apart")
    func twoItems() {
        explore(
            Scenario(
                offers: [
                    Offer(
                        name: "A",
                        items: [
                            Item(index: 0, name: "a", isFolder: false, staging: "/s/A/0/a"),
                            Item(index: 1, name: "a", isFolder: false, staging: "/s/A/1/a"),
                        ])
                ],
                budget: 12,
                content: [
                    "/s/A/0/a": .file(size: 100, seed: 6),
                    "/s/A/1/a": .file(size: 200, seed: 7),
                ]))
    }

    private func explore(_ scenario: Scenario, walks: Int = 4_000, steps: Int = 60) {
        var random = SplitMix64(seed: 0x4B45_524E_4F56_4146)
        for _ in 0..<walks {
            var world = World(scenario)
            var trace: [String] = []
            for _ in 0..<steps {
                var actions = world.actions()
                // Close is taken one time in twenty while anything else can be.
                if case .close? = actions.first, actions.count > 1, random.next() % 20 != 0 { actions.removeFirst() }
                guard !actions.isEmpty else { break }
                let action = actions[Int(random.next() % UInt64(actions.count))]
                trace.append(String(describing: action))
                if let violation = world.apply(action) {
                    Issue.record("\(violation)\n  after: \(trace.joined(separator: "\n         "))")
                    return
                }
            }
        }
    }
}

/// Steele, Lea and Flood's SplitMix64: the same choices from the same seed on every run.
private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

// MARK: - The model

private struct Scenario: Hashable {
    let offers: [Offer]
    let budget: Int
    /// Whether the kernel also looks up a name nothing has, reads attributes and statistics, and forgets.
    let probes: Bool
    let content: ModelContent

    init(
        offers: [Offer], budget: Int, probes: Bool = true, readLimit: Int = .max, content: [String: ModelContent.Entry]
    ) {
        self.offers = offers
        self.budget = budget
        self.probes = probes
        self.content = ModelContent(
            entries: Dictionary(uniqueKeysWithValues: content.map { (Array($0.utf8), $1) }), readLimit: readLimit)
    }
}

private struct Offer: Hashable {
    let name: [UInt8]
    let items: [Item]

    init(name: String, items: [Item]) {
        self.name = Array(name.utf8)
        self.items = items
    }
}

private struct Item: Hashable {
    let index: Int
    let name: [UInt8]
    let isFolder: Bool
    let staging: [UInt8]

    init(index: Int, name: String, isFolder: Bool, staging: String) {
        self.index = index
        self.name = Array(name.utf8)
        self.isFolder = isFolder
        self.staging = Array(staging.utf8)
    }
}

/// Landed content: files whose bytes the model computes, folders and symlinks, each at an absolute path, a read of
/// which gives no more than `readLimit` bytes. A descriptor names a path for good, so opening and closing change
/// nothing.
private struct ModelContent: FUSEContent, Hashable {
    enum Entry: Hashable {
        case file(size: Int, seed: UInt8)
        /// A file whose status says `size` bytes and which holds only the first `stored` of them.
        case truncated(size: Int, seed: UInt8, stored: Int)
        case directory([String])
        case symlink(String)
    }

    let entries: [[UInt8]: Entry]
    let readLimit: Int
    private let paths: [[UInt8]]

    init(entries: [[UInt8]: Entry], readLimit: Int) {
        self.entries = entries
        self.readLimit = readLimit
        paths = entries.keys.sorted { $0.lexicographicallyPrecedes($1) }
    }

    static func byte(seed: UInt8, at offset: Int) -> UInt8 {
        UInt8(truncatingIfNeeded: Int(seed) &* 37 &+ offset &* 13 &+ offset >> 8)
    }

    /// The bytes a file holds from `offset`, no more than `count`; nil for anything but a file.
    func bytes(at path: [UInt8], from offset: Int, count: Int) -> [UInt8]? {
        let (stored, seed): (Int, UInt8)
        switch entries[path] {
        case .file(let size, let fileSeed): (stored, seed) = (size, fileSeed)
        case .truncated(_, let fileSeed, let held): (stored, seed) = (held, fileSeed)
        default: return nil
        }
        guard offset < stored else { return [] }
        return (offset..<min(offset + count, stored)).map { Self.byte(seed: seed, at: $0) }
    }

    /// What a READ of `count` bytes at `offset` answers: the bytes the file's size covers there, or nil where it holds
    /// fewer of them.
    func read(at path: [UInt8], from offset: Int, count: Int) -> [UInt8]? {
        guard let size = status(at: path)?.size, let bytes = bytes(at: path, from: offset, count: count) else {
            return nil
        }
        return bytes.count == max(min(count, Int(size) - offset), 0) ? bytes : nil
    }

    func status(at path: [UInt8]) -> FileStatus? {
        guard let entry = entries[path], let index = paths.firstIndex(of: path) else { return nil }
        let time = FileTime(seconds: 1_700_000_000 + Int64(index), nanoseconds: Int64(index))
        switch entry {
        case .file(let size, _), .truncated(let size, _, _):
            return FileStatus(
                kind: .regular, permissions: 0o640, device: 1, inode: UInt64(index), size: Int64(size),
                modificationTime: time)
        case .directory:
            return FileStatus(
                kind: .directory, permissions: 0o750, device: 1, inode: UInt64(index), modificationTime: time)
        case .symlink(let target):
            return FileStatus(
                kind: .symbolicLink, permissions: 0o777, device: 1, inode: UInt64(index),
                size: Int64(target.utf8.count),
                modificationTime: time)
        }
    }

    private func path(_ name: [UInt8], in directory: Int32) throws(TreeFileSystemError) -> [UInt8] {
        if directory == treeRootDirectory { return name }
        let index = Int(directory) - 100
        guard paths.indices.contains(index) else { throw TreeFileSystemError(code: EBADF) }
        return paths[index] + [0x2F] + name
    }

    private func descriptor(_ path: [UInt8]) -> Int32 {
        Int32(100 + (paths.firstIndex(of: path) ?? -100))
    }

    func status(of name: [UInt8], in directory: Int32) throws(TreeFileSystemError) -> FileStatus {
        guard let status = status(at: try path(name, in: directory)) else { throw TreeFileSystemError(code: ENOENT) }
        return status
    }

    func openDirectory(_ name: [UInt8], in directory: Int32) throws(TreeFileSystemError) -> Int32 {
        let path = try path(name, in: directory)
        switch entries[path] {
        case .directory: return descriptor(path)
        case nil: throw TreeFileSystemError(code: ENOENT)
        default: throw TreeFileSystemError(code: ENOTDIR)
        }
    }

    func openFile(_ name: [UInt8], in directory: Int32) throws(TreeFileSystemError) -> Int32 {
        let path = try path(name, in: directory)
        switch entries[path] {
        case .file, .truncated, .directory: return descriptor(path)
        case .symlink: throw TreeFileSystemError(code: ELOOP)
        case nil: throw TreeFileSystemError(code: ENOENT)
        }
    }

    func names(in directory: Int32) throws(TreeFileSystemError) -> [[UInt8]] {
        guard case .directory(let names) = entries[try path([], in: directory).dropLast()] else {
            throw TreeFileSystemError(code: ENOTDIR)
        }
        return names.map { Array($0.utf8) }
    }

    func linkTarget(of name: [UInt8], in directory: Int32) throws(TreeFileSystemError) -> [UInt8] {
        guard case .symlink(let target) = entries[try path(name, in: directory)] else {
            throw TreeFileSystemError(code: EINVAL)
        }
        return Array(target.utf8)
    }

    func read(_ descriptor: Int32, into buffer: UnsafeMutableRawBufferPointer, at offset: Int64)
        throws(TreeFileSystemError) -> Int
    {
        let path = try path([], in: descriptor).dropLast()
        guard let bytes = bytes(at: Array(path), from: Int(offset), count: min(buffer.count, readLimit)) else {
            throw TreeFileSystemError(code: EISDIR)
        }
        for (index, byte) in bytes.enumerated() { buffer[index] = byte }
        return bytes.count
    }

    func close(_ descriptor: Int32) {}
}

private enum Action: CustomStringConvertible {
    case publish(Int)
    case withdraw(FUSERegistration)
    case land(FUSEItem, succeeds: Bool)
    case close
    case lookup(UInt64, [UInt8])
    case getattr(UInt64)
    case readlink(UInt64)
    case open(UInt64)
    case read(UInt64, offset: UInt64)
    case release(UInt64)
    case opendir(UInt64)
    case readdir(UInt64, size: UInt32)
    /// READDIRs of `size` bytes until one comes back empty.
    case readdirToEnd(UInt64, size: UInt32)
    case releasedir(UInt64)
    case forget(UInt64)
    case interrupt(UInt64)
    case statfs

    var description: String {
        switch self {
        case .publish(let index): "publish offer #\(index)"
        case .withdraw(let registration): "withdraw registration \(registration.id)"
        case .land(let item, let succeeds):
            "landing of \(String(decoding: item.offer, as: UTF8.self))/\(item.index) \(succeeds ? "lands" : "fails")"
        case .close: "close"
        case .lookup(let node, let name): "LOOKUP \(String(decoding: name, as: UTF8.self)) in \(node)"
        case .getattr(let node): "GETATTR \(node)"
        case .readlink(let node): "READLINK \(node)"
        case .open(let node): "OPEN \(node)"
        case .read(let handle, let offset): "READ fh \(handle) at \(offset)"
        case .release(let handle): "RELEASE fh \(handle)"
        case .opendir(let node): "OPENDIR \(node)"
        case .readdir(let handle, let size): "READDIR fh \(handle), \(size) bytes"
        case .readdirToEnd(let handle, let size): "READDIR fh \(handle) to its end, \(size) bytes each"
        case .releasedir(let handle): "RELEASEDIR fh \(handle)"
        case .forget(let node): "FORGET \(node)"
        case .interrupt(let unique): "INTERRUPT \(unique)"
        case .statfs: "STATFS"
        }
    }
}

/// What the kernel holds of a node: the path of names it was looked up by from the root, and its lookups.
private struct KernelNode: Hashable {
    let path: [[UInt8]]
    var lookups: UInt64
}

private struct Listing: Hashable {
    let node: UInt64
    /// What the directory held when it was opened.
    let expected: [[UInt8]]
    var cookie: UInt64 = 0
    var names: [[UInt8]] = []
    var done = false
}

private struct World {
    let scenario: Scenario
    var fileSystem: FUSEFileSystem<ModelContent>
    /// Each standing registration, and the offer it holds.
    var registrations: [(registration: FUSERegistration, offer: [UInt8])] = []
    var nextOffer = 0
    var landing: Set<FUSEItem> = []
    var landed: [FUSEItem: Bool] = [:]
    var closed = false
    /// The inputs still taken after close.
    var afterClose = 8
    /// The lookups held when it closed.
    var heldAtClose: [UInt64] = []
    var budget: Int
    var nodes: [UInt64: KernelNode] = [1: KernelNode(path: [], lookups: 1)]
    /// Every node id ever given out, and the path it names: (a) checks none names two.
    var named: [UInt64: [[UInt8]]] = [1: []]
    /// Each held LOOKUP: the path it looks up.
    var held: [UInt64: [[UInt8]]] = [:]
    var files: [UInt64: UInt64] = [:]
    var listings: [UInt64: Listing] = [:]
    var statted = false
    /// The paths a name the model does not hold was looked up in, once each.
    var probed: Set<[[UInt8]]> = []

    static let unknown = Array("zz".utf8)

    init(_ scenario: Scenario) {
        self.scenario = scenario
        budget = scenario.budget
        fileSystem = FUSEFileSystem(
            content: scenario.content, uid: 501, gid: 20, mounted: FileTime(seconds: 1_000, nanoseconds: 0))
    }

    // MARK: Expectations

    private func offer(_ name: [UInt8]) -> Offer? { scenario.offers.first { $0.name == name } }

    /// Whether a registration holds `offer`.
    private func stands(_ offer: [UInt8]) -> Bool { registrations.contains { $0.offer == offer } }

    private func item(_ path: [[UInt8]]) -> Item? {
        guard path.count >= 3, let offer = offer(path[0]) else { return nil }
        return offer.items.first { Array(String($0.index).utf8) == path[1] && $0.name == path[2] }
    }

    /// Where an entry at `path`, depth 3 or more, landed.
    private func staging(_ path: [[UInt8]]) -> [UInt8]? {
        guard let item = item(path) else { return nil }
        return path.dropFirst(3).reduce(item.staging) { $0 + [0x2F] + $1 }
    }

    /// The attributes `path` has, nil where it names nothing landed or published.
    private func attributes(_ path: [[UInt8]]) -> (mode: UInt32, size: UInt64)? {
        switch path.count {
        case 0, 1: return (0o040100, 0)
        case 2: return (0o040500, 0)
        default:
            guard let staging = staging(path), let status = scenario.content.status(at: staging) else { return nil }
            return (status.kind.typeBits | status.permissions, UInt64(status.size))
        }
    }

    private func check(_ entry: [UInt8], path: [[UInt8]]) -> String? {
        let reader = FUSEReader(Array(entry.dropFirst(16)))
        // `fuse_out_header` and `fuse_entry_out` (fuse.h).
        guard entry.count == 16 + 128 else { return "an entry of \(entry.count) bytes" }
        let node = reader.u64(0)
        if let other = named[node], other != path { return "node \(node) names \(other) and \(path)" }
        guard let expected = attributes(path) else { return "an entry for \(path), which is nothing" }
        guard reader.u64(40) == node, reader.u32(40 + 60) == expected.mode, reader.u64(40 + 8) == expected.size else {
            return "the entry for \(path) is mode \(reader.u32(100)) size \(reader.u64(48)), not \(expected)"
        }
        return nil
    }

    // MARK: Actions

    func actions() -> [Action] {
        guard !closed else { return afterClose > 0 ? inputsAfterClose() : [] }
        var actions: [Action] = [.close]
        if nextOffer < scenario.offers.count { actions.append(.publish(nextOffer)) }
        // A second registration of a standing offer, for (e): withdrawing either leaves the other's paths served.
        for (index, offer) in scenario.offers.enumerated()
        where registrations.filter({ $0.offer == offer.name }).count == 1 {
            actions.append(.publish(index))
        }
        for (registration, _) in registrations { actions.append(.withdraw(registration)) }
        let landings = landing.sorted {
            $0.index < $1.index || ($0.index == $1.index && $0.offer.lexicographicallyPrecedes($1.offer))
        }
        for item in landings { actions += [.land(item, succeeds: true), .land(item, succeeds: false)] }
        for unique in held.keys.sorted() { actions.append(.interrupt(unique)) }
        // The kernel looks a name up only while it holds none of it and no lookup of it is held; looking one up
        // costs no budget, and an offer's again, as the kernel does at each walk, does.
        for id in nodes.keys.sorted() {
            guard let node = nodes[id] else { continue }
            for name in childNames(node.path) where !held.values.contains(node.path + [name]) {
                if name == Self.unknown {
                    if scenario.probes, !probed.contains(node.path), budget > 0 { actions.append(.lookup(id, name)) }
                } else if !holds(node.path + [name]) || (node.path.isEmpty && budget > 0) {
                    actions.append(.lookup(id, name))
                }
            }
        }
        guard budget > 0 else { return actions }
        if !statted, scenario.probes { actions.append(.statfs) }
        for id in nodes.keys.sorted() {
            guard let node = nodes[id] else { continue }
            // The kernel holds a node while a file or listing of it is open, or a node below it is held.
            let pinned =
                files.values.contains(id) || listings.values.contains { $0.node == id }
                || nodes.values.contains {
                    $0.path.count > node.path.count && Array($0.path.prefix(node.path.count)) == node.path
                }
            if id != 1, scenario.probes { actions.append(.getattr(id)) }
            if id != 1, !pinned { actions.append(.forget(id)) }
            guard node.path.count >= 3, let staging = staging(node.path) else {
                if !listings.values.contains(where: { $0.node == id }) { actions.append(.opendir(id)) }
                continue
            }
            switch scenario.content.entries[staging] {
            case .file, .truncated:
                if !files.values.contains(id) { actions.append(.open(id)) }
            case .directory:
                if !listings.values.contains(where: { $0.node == id }) { actions.append(.opendir(id)) }
            case .symlink: actions.append(.readlink(id))
            case nil: break
            }
        }
        for handle in files.keys.sorted() {
            actions += [.read(handle, offset: 0), .read(handle, offset: 4_500), .release(handle)]
        }
        for (handle, listing) in listings.sorted(by: { $0.key < $1.key }) {
            if !listing.done {
                actions += [
                    .readdir(handle, size: 100), .readdir(handle, size: 4_096), .readdirToEnd(handle, size: 100),
                ]
            }
            actions.append(.releasedir(handle))
        }
        return actions
    }

    /// One of every input after close: the landings it left, withdrawals, publications, and a request of each kind.
    private func inputsAfterClose() -> [Action] {
        var actions: [Action] = scenario.offers.indices.map { .publish($0) }
        for item in landing.sorted(by: { $0.index < $1.index }) {
            actions += [.land(item, succeeds: true), .land(item, succeeds: false)]
        }
        for (registration, _) in registrations { actions.append(.withdraw(registration)) }
        for unique in heldAtClose { actions.append(.interrupt(unique)) }
        for id in nodes.keys.sorted() {
            actions += [.lookup(id, Self.unknown), .getattr(id), .readlink(id), .open(id), .opendir(id), .forget(id)]
        }
        for handle in files.keys.sorted() { actions += [.read(handle, offset: 0), .release(handle)] }
        for handle in listings.keys.sorted() { actions += [.readdir(handle, size: 100), .releasedir(handle)] }
        actions.append(.statfs)
        return actions
    }

    /// The names a lookup in `path` tries: what the model has there, and one it does not.
    private func childNames(_ path: [[UInt8]], listing: Bool = false) -> [[UInt8]] {
        var names: [[UInt8]] = [Self.unknown]
        switch path.count {
        case 0: names += scenario.offers.map(\.name)
        case 1: names += (offer(path[0])?.items.map { Array(String($0.index).utf8) } ?? [])
        case 2:
            // A withdrawn offer's items are gone from its listing as from its lookups.
            guard stands(path[0]) || !listing else { break }
            names += offer(path[0])?.items.filter { Array(String($0.index).utf8) == path[1] }.map(\.name) ?? []
        default:
            guard let staging = staging(path), case .directory(let children) = scenario.content.entries[staging] else {
                return []
            }
            names += children.map { Array($0.utf8) }
        }
        return names
    }

    /// Carries out `action`; the violated property, or nil.
    mutating func apply(_ action: Action) -> String? {
        guard !closed else { return applyAfterClose(action) }
        switch action {
        case .publish(let index):
            let offer = scenario.offers[index]
            nextOffer = max(nextOffer, index + 1)
            guard let registration = publish(offer) else { return "(e) publishing \(action) gave no registration" }
            let expected = offer.items.map { offer.name + [0x2F] + Array(String($0.index).utf8) + [0x2F] + $0.name }
            guard registration.paths == expected else {
                return "(e) \(action) is served at \(registration.paths.map { String(decoding: $0, as: UTF8.self) })"
            }
            registrations.append((registration, offer.name))
            return nil
        case .withdraw(let registration):
            guard let index = registrations.firstIndex(where: { $0.registration == registration }) else { return nil }
            let offer = registrations.remove(at: index).offer
            let failing = stands(offer) ? [:] : held.filter { $0.value[0] == offer }
            return answers(
                fileSystem.handle(.withdraw(registration)), expecting: failing.mapValues { _ in .error(.inputOutput) })
        case .land(let item, let succeeds):
            landing.remove(item)
            landed[item] = succeeds
            let path =
                succeeds
                ? scenario.offers.first { $0.name == item.offer }?.items.first { $0.index == item.index }?.staging : nil
            let waiting = held.filter { $0.value[0] == item.offer && self.item($0.value)?.index == item.index }
            return answers(
                fileSystem.handle(.landed(item, path: path)),
                expecting: waiting.mapValues { succeeds ? .entry($0) : .error(.inputOutput) })
        case .close:
            closed = true
            heldAtClose = held.keys.sorted()
            return answers(fileSystem.handle(.close), expecting: held.mapValues { _ in .error(.inputOutput) })
        case .interrupt(let unique):
            let outputs = request(.interrupt(target: unique), node: 0)
            return answers(outputs, expecting: [unique: .error(.interrupted)])
        case .lookup(let parent, let name):
            if let path = nodes[parent]?.path, name == Self.unknown || holds(path + [name]) { budget -= 1 }
            return kernelRequest(action)
        default:
            budget -= 1
            return kernelRequest(action)
        }
    }

    private mutating func publish(_ offer: Offer) -> FUSERegistration? {
        let items = offer.items.map { FUSEPublishedItem(index: $0.index, name: $0.name, isFolder: $0.isFolder) }
        return fileSystem.publish(offer: offer.name, items: items, at: .init(seconds: 5, nanoseconds: 0))
    }

    /// Carries out `action` after close, when it must yield nothing.
    private mutating func applyAfterClose(_ action: Action) -> String? {
        afterClose -= 1
        let outputs: [FUSEFileSystem<ModelContent>.Output]
        switch action {
        case .publish(let index):
            guard publish(scenario.offers[index]) == nil else { return "(b) \(action) after close was registered" }
            return nil
        case .withdraw(let registration):
            outputs = fileSystem.handle(.withdraw(registration))
        case .land(let item, let succeeds):
            let path = scenario.offers.first { $0.name == item.offer }?.items.first { $0.index == item.index }?.staging
            outputs = fileSystem.handle(.landed(item, path: succeeds ? path : nil))
        case .close:
            outputs = fileSystem.handle(.close)
        case .lookup(let node, let name): outputs = request(.lookup(name: name), node: node)
        case .getattr(let node): outputs = request(.getattr, node: node)
        case .readlink(let node): outputs = request(.readlink, node: node)
        case .open(let node): outputs = request(.open(flags: 0), node: node)
        case .read(let handle, let offset):
            outputs = request(.read(handle: handle, offset: offset, size: 4_096), node: files[handle] ?? 1)
        case .release(let handle): outputs = request(.release(handle: handle), node: files[handle] ?? 1)
        case .opendir(let node): outputs = request(.opendir, node: node)
        case .readdir(let handle, let size), .readdirToEnd(let handle, let size):
            let listing = listings[handle]
            outputs = request(
                .readdir(handle: handle, offset: listing?.cookie ?? 0, size: size), node: listing?.node ?? 1)
        case .releasedir(let handle): outputs = request(.releasedir(handle: handle), node: listings[handle]?.node ?? 1)
        case .forget(let node): outputs = request(.forget([FUSEForget(node: node, count: 1)]), node: node)
        case .interrupt(let unique): outputs = request(.interrupt(target: unique), node: 0)
        case .statfs: outputs = request(.statfs, node: 1)
        }
        return outputs.isEmpty ? nil : "(b) \(action) after close gave \(outputs)"
    }

    private func holds(_ path: [[UInt8]]) -> Bool { nodes.values.contains { $0.path == path } }

    /// The id of the next request: the lowest not waiting, as an id only names a request while it waits.
    private var freeUnique: UInt64 {
        var unique: UInt64 = 10
        while held[unique] != nil { unique += 2 }
        return unique
    }

    /// One reply's body, or why there is none.
    private enum Single {
        case body([UInt8])
        case failure(String)
    }

    private enum Expected {
        case entry([[UInt8]])
        case error(FUSEErrno)
    }

    /// The replies `outputs` carry are exactly `expected`, and nothing starts a landing.
    private mutating func answers(
        _ outputs: [FUSEFileSystem<ModelContent>.Output], expecting expected: [UInt64: Expected]
    ) -> String? {
        var expected = expected
        for output in outputs {
            guard case .reply(let bytes) = output else { return "(c) a landing started outside a lookup: \(output)" }
            let reader = FUSEReader(bytes)
            let unique = reader.u64(8)
            guard let expectation = expected.removeValue(forKey: unique) else {
                return "(b) a reply to \(unique), which nothing waits on"
            }
            held[unique] = nil
            let error = Int32(bitPattern: reader.u32(4))
            switch expectation {
            case .error(let errno):
                guard error == -errno.rawValue else { return "(b) \(unique) answered \(error), not -\(errno.rawValue)" }
            case .entry(let path):
                guard error == 0 else { return "(b) the held lookup of \(path) failed \(error)" }
                if let violation = check(bytes, path: path) { return "(a) \(violation)" }
                gave(bytes, path: path)
            }
        }
        guard expected.isEmpty else { return "(b) \(expected.keys.sorted()) got no reply" }
        return nil
    }

    /// The kernel took an entry for `path`: it holds one more lookup of it.
    private mutating func gave(_ entry: [UInt8], path: [[UInt8]]) {
        let node = FUSEReader(Array(entry.dropFirst(16))).u64(0)
        named[node] = path
        nodes[node, default: KernelNode(path: path, lookups: 0)].lookups += 1
    }

    /// Sends `request` about `node` as the kernel's bytes, decoded as the device's are.
    private mutating func request(_ request: FUSERequest, node: UInt64) -> [FUSEFileSystem<ModelContent>.Output] {
        let unique = freeUnique
        var body: [UInt8] = []
        let opcode: UInt32
        switch request {
        case .lookup(let name):
            opcode = 1
            body = name + [0]
        case .forget(let forgets):
            opcode = 42
            body = le32(UInt32(forgets.count)) + le32(0) + forgets.flatMap { le64($0.node) + le64($0.count) }
        case .getattr:
            opcode = 3
            body = le32(0) + le32(0) + le64(0)
        case .readlink:
            opcode = 5
        case .open(let flags):
            opcode = 14
            body = le32(flags) + le32(0)
        case .read(let handle, let offset, let size), .readdir(let handle, let offset, let size):
            if case .read = request { opcode = 15 } else { opcode = 28 }
            body = le64(handle) + le64(offset) + le32(size) + le32(0) + le64(0) + le32(0) + le32(0)
        case .release(let handle), .releasedir(let handle):
            if case .release = request { opcode = 18 } else { opcode = 29 }
            body = le64(handle) + le32(0) + le32(0) + le64(0)
        case .opendir:
            opcode = 27
            body = le32(0) + le32(0)
        case .statfs:
            opcode = 17
        case .interrupt(let target):
            opcode = 36
            body = le64(target)
        case .flush, .initialize, .unsupported:
            preconditionFailure("the model kernel sends no \(request)")
        }
        var bytes = le32(UInt32(40 + body.count)) + le32(opcode) + le64(unique) + le64(node)
        bytes += le32(501) + le32(20) + le32(99) + le32(0) + body
        guard let incoming = FUSEIncoming(bytes) else { preconditionFailure("\(request) did not decode") }
        return fileSystem.handle(.request(incoming))
    }

    /// One reply to the request just sent, to `unique`; its bytes after the header, or the error.
    private func single(_ outputs: [FUSEFileSystem<ModelContent>.Output], _ unique: UInt64) -> Single {
        guard outputs.count == 1, case .reply(let bytes) = outputs[0] else {
            return .failure("(b) \(outputs.count) outputs to one request: \(outputs)")
        }
        let reader = FUSEReader(bytes)
        guard reader.u64(8) == unique, Int(reader.u32(0)) == bytes.count else {
            return .failure("(b) a reply to \(reader.u64(8)) of \(reader.u32(0)) bytes")
        }
        let error = Int32(bitPattern: reader.u32(4))
        guard error == 0 else { return .failure("error \(-error)") }
        return .body(Array(bytes.dropFirst(16)))
    }

    private mutating func kernelRequest(_ action: Action) -> String? {
        let unique = freeUnique
        switch action {
        case .lookup(let parent, let name):
            guard let parentPath = nodes[parent]?.path else { return nil }
            if name == Self.unknown { probed.insert(parentPath) }
            let path = parentPath + [name]
            let outputs = request(.lookup(name: name), node: parent)
            return lookedUp(path, outputs, unique)
        case .getattr(let id):
            guard let path = nodes[id]?.path else { return nil }
            switch single(request(.getattr, node: id), unique) {
            case .failure(let failure): return "GETATTR of \(path): \(failure)"
            case .body(let body):
                let reader = FUSEReader(body)
                guard let expected = attributes(path), reader.u32(16 + 60) == expected.mode,
                    reader.u64(16 + 8) == expected.size, reader.u64(16) == id
                else {
                    return
                        "(a) GETATTR of \(path) gave mode \(FUSEReader(body).u32(76)) size \(FUSEReader(body).u64(24))"
                }
                return nil
            }
        case .readlink(let id):
            guard let path = nodes[id]?.path, let staging = staging(path),
                case .symlink(let target) = scenario.content.entries[staging]
            else { return nil }
            switch single(request(.readlink, node: id), unique) {
            case .failure(let failure): return "READLINK of \(path): \(failure)"
            case .body(let body): return body == Array(target.utf8) ? nil : "READLINK of \(path) gave \(body)"
            }
        case .open(let id):
            guard let path = nodes[id]?.path else { return nil }
            switch single(request(.open(flags: 0), node: id), unique) {
            case .failure(let failure): return "OPEN of \(path): \(failure)"
            case .body(let body):
                let handle = FUSEReader(body).u64(0)
                guard files[handle] == nil, listings[handle] == nil else { return "OPEN gave handle \(handle) again" }
                files[handle] = id
                return nil
            }
        case .read(let handle, let offset):
            guard let id = files[handle], let path = nodes[id]?.path, let staging = staging(path) else { return nil }
            let expected = scenario.content.read(at: staging, from: Int(offset), count: 4_096)
            switch (single(request(.read(handle: handle, offset: offset, size: 4_096), node: id), unique), expected) {
            case (.failure(let failure), nil) where failure == "error \(FUSEErrno.inputOutput.rawValue)":
                return nil
            case (.failure(let failure), _): return "(a) READ of \(path) at \(offset): \(failure)"
            case (.body(let body), let expected):
                guard body == expected else {
                    return
                        "(a) READ of \(path) at \(offset) gave \(body.count) bytes, not \(expected.map { "the file's \($0.count)" } ?? "EIO")"
                }
                return nil
            }
        case .release(let handle):
            guard let id = files.removeValue(forKey: handle) else { return nil }
            if case .failure(let failure) = single(request(.release(handle: handle), node: id), unique) {
                return "RELEASE: \(failure)"
            }
            return nil
        case .opendir(let id):
            guard let path = nodes[id]?.path else { return nil }
            let outputs = request(.opendir, node: id)
            let result = single(outputs, unique)
            guard path.count >= 2 else {
                if case .failure(let failure) = result, failure == "error \(FUSEErrno.accessDenied.rawValue)" {
                    return nil
                }
                return "the root or an offer was listed: \(result)"
            }
            switch result {
            case .failure(let failure): return "OPENDIR of \(path): \(failure)"
            case .body(let body):
                let expected = childNames(path, listing: true).dropFirst().sorted { $0.lexicographicallyPrecedes($1) }
                listings[FUSEReader(body).u64(0)] = Listing(node: id, expected: [[0x2E], [0x2E, 0x2E]] + expected)
                return nil
            }
        case .readdir(let handle, let size):
            guard var listing = listings[handle], let path = nodes[listing.node]?.path else { return nil }
            switch single(
                request(.readdir(handle: handle, offset: listing.cookie, size: size), node: listing.node), unique)
            {
            case .failure(let failure): return "READDIR of \(path): \(failure)"
            case .body(let body):
                guard body.count <= Int(size) else { return "(d) a READDIR of \(size) bytes gave \(body.count)" }
                var offset = 0
                while offset < body.count {
                    let reader = FUSEReader(Array(body[offset...]))
                    let length = Int(reader.u32(16))
                    let name = Array(body[offset + 24..<offset + 24 + length])
                    let node = reader.u64(0)
                    listing.cookie = reader.u64(8)
                    guard !listing.names.contains(name) else {
                        return "(d) \(path) listed \(String(decoding: name, as: UTF8.self)) twice"
                    }
                    listing.names.append(name)
                    if name != [0x2E], name != [0x2E, 0x2E] {
                        if let other = named[node], other != path + [name] {
                            return "(a) node \(node) is listed as \(path + [name]) and named \(other)"
                        }
                        named[node] = path + [name]
                    }
                    offset += (24 + length + 7) & ~7
                }
                if body.isEmpty {
                    listing.done = true
                    let expected = listing.expected
                    let listed =
                        [listing.names[0], listing.names[1]]
                        + listing.names.dropFirst(2).sorted { $0.lexicographicallyPrecedes($1) }
                    guard listing.names.count >= 2, listed == expected else {
                        return "(d) \(path) listed \(listing.names.map { String(decoding: $0, as: UTF8.self) })"
                    }
                }
                listings[handle] = listing
                return nil
            }
        case .readdirToEnd(let handle, let size):
            for _ in 0..<16 where listings[handle]?.done == false {
                if let violation = kernelRequest(.readdir(handle, size: size)) { return violation }
            }
            return listings[handle]?.done == false ? "(d) a listing read in \(size)-byte batches never ended" : nil
        case .releasedir(let handle):
            guard let listing = listings.removeValue(forKey: handle) else { return nil }
            if case .failure(let failure) = single(request(.releasedir(handle: handle), node: listing.node), unique) {
                return "RELEASEDIR: \(failure)"
            }
            return nil
        case .forget(let id):
            guard let node = nodes.removeValue(forKey: id) else { return nil }
            let outputs = request(.forget([FUSEForget(node: id, count: node.lookups)]), node: id)
            return outputs.isEmpty ? nil : "(b) FORGET was answered"
        case .statfs:
            statted = true
            switch single(request(.statfs, node: 1), unique) {
            case .failure(let failure): return "STATFS: \(failure)"
            case .body(let body): return body.count == FUSELayout.statfsOut ? nil : "STATFS of \(body.count) bytes"
            }
        default:
            return nil
        }
    }

    private mutating func lookedUp(
        _ path: [[UInt8]], _ outputs: [FUSEFileSystem<ModelContent>.Output], _ unique: UInt64
    )
        -> String?
    {
        let standing = stands(path[0])
        var expectation: Expected
        switch path.count {
        case 1:
            expectation = standing ? .entry(path) : .error(.noEntry)
        case 2:
            let exists = offer(path[0])?.items.contains { Array(String($0.index).utf8) == path[1] } ?? false
            expectation = standing && exists ? .entry(path) : .error(.noEntry)
        case 3:
            guard standing, let item = item(path) else {
                expectation = .error(.noEntry)
                break
            }
            let ref = FUSEItem(offer: path[0], index: item.index)
            switch landed[ref] {
            case true?: expectation = .entry(path)
            case false?: expectation = .error(.inputOutput)
            case nil:
                let first = !landing.contains(ref)
                let landed = outputs.filter { if case .land = $0 { true } else { false } }
                guard landed == (first ? [.land(ref)] : []), outputs.count == landed.count else {
                    return
                        "(c) a lookup of \(path) held as \(outputs), with the landing \(first ? "not yet" : "already") asked"
                }
                landing.insert(ref)
                held[unique] = path
                return nil
            }
        default:
            let exists = staging(path).flatMap { scenario.content.status(at: $0) } != nil
            expectation = exists ? .entry(path) : .error(.noEntry)
        }
        return answers(outputs, expecting: [unique: expectation])
    }
}
#endif
