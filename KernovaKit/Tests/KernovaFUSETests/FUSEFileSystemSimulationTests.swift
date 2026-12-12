#if canImport(Darwin) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import KernovaFileTree
import Testing

@testable import KernovaFUSE

/// A model kernel and a model clipboard drive the filesystem through hundreds of walks of seeded random choices,
/// each within its scenario's budget of requests: lookups, attribute reads, opens, reads at several offsets, listings
/// in batches of several sizes, forgets, interrupts of held requests and releases, interleaved with publications of
/// each offer, their withdrawals, the pulls the filesystem asks for — a file handed over, then landing in steps, then
/// landing whole or failing, or landing whole before any hand-over, as a pull its hold joined does; a folder landing or
/// failing — events of pulls it already cancelled, and close, then a few of every input after it. The kernel model keeps the kernel's own rules: it names only nodes it holds, looks a name
/// up only while it holds none of it and no lookup of it is held, holds a node while anything below it or open on it
/// is held, and releases a file's handle only once no READ of it is held. It keeps what each READ of a pulled file
/// answered as `fuse_open` keeps the page cache: a READ of what it kept is answered from it, and an OPEN answered
/// without `FOPEN_KEEP_CACHE` drops all of it before that open returns, other handles' opens and READs running
/// meanwhile. A file being landed reads only what its pull landed, and every pull after a cancelled one reads the file
/// as changed; landed content may read in short pieces, and may hold fewer bytes than its size says. It asserts:
///
/// - (a) every READ answers the model file's bytes at its offset, as the pull that runs or landed reads them, or `EIO`
///   where the file holds fewer bytes than its size or its pull failed, never before every byte it asks for has landed,
///   and the one holding the file's last byte only once its pull landed whole; an OPEN while the kernel keeps bytes of
///   a cancelled pull keeps no cache; every entry and attribute given out is the item's stated one, or the landed
///   entry's; no node id ever names two entries;
/// - (b) every request but FORGET and INTERRUPT gets exactly one reply — a held one when its bytes land, its pull
///   lands or fails, its offer is withdrawn, at its INTERRUPT or close — and nothing is answered twice, or at all after
///   close;
/// - (c) a file is pulled only by a READ while no pull of it runs, a folder only by its listing or a lookup inside it
///   while it has not landed;
/// - (d) a listing read in batches of any size names each entry once, as the model holds it;
/// - (f) a pull is cancelled exactly when the last handle of its file closes before it landed.
@Suite("The FUSE filesystem's simulation")
struct FUSEFileSystemSimulationTests {
    @Test("A folder's landing, its listing, its entries' attributes and bytes, and a symlink")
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

    @Test("A file read again after its reader stopped, changed meanwhile")
    func readAgain() {
        explore(
            Scenario(
                offers: [Offer(name: "A", items: [Item(index: 0, name: "a", isFolder: false, staging: "/s/A/0/a")])],
                budget: 40, probes: false, stopsReading: 8, staleEvents: 24,
                lead: [
                    .publish, .lookup, .lookup, .lookup, .open, .read, .interrupt, .release, .withdraw, .open,
                ],
                content: [
                    "/s/A/0/a": .file(size: 9_000, seed: 11)
                ]),
            steps: 90)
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

    @Test("A file read in short pieces once landed, and one holding fewer bytes than its size")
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

    private func explore(_ scenario: Scenario, walks: Int = 500, steps: Int = 70) {
        var random = SplitMix64(seed: 0x4B45_524E_4F56_4146)
        // A scenario's lead opens the walks after the random ones, so the random walks are the same with or without it.
        for walk in 0..<(walks + (scenario.lead.isEmpty ? 0 : 50)) {
            var world = World(scenario)
            var trace: [String] = []
            var lead = walk < walks ? [] : scenario.lead[...]
            for _ in 0..<steps {
                var actions = world.actions()
                if let step = lead.popFirst() {
                    guard let action = actions.last(where: step.matches) else { continue }
                    trace.append(String(describing: action))
                    if let violation = world.apply(action) {
                        Issue.record(
                            "\(violation)\n  in walk \(walk), after: \(trace.joined(separator: "\n         "))")
                        return
                    }
                    continue
                }
                // Close is taken one time in twenty while anything else can be.
                if case .close? = actions.first, actions.count > 1, random.next() % 20 != 0 { actions.removeFirst() }
                guard !actions.isEmpty else { break }
                let action = actions[Int(random.next() % UInt64(actions.count))]
                trace.append(String(describing: action))
                if let violation = world.apply(action) {
                    Issue.record("\(violation)\n  in walk \(walk), after: \(trace.joined(separator: "\n         "))")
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
    /// How many times more often than any other the kernel opens, reads or stops reading a file — interrupting a
    /// READ, releasing it — and a pull hands its file over or lands further: so a walk reaches a file read again after
    /// its reader stopped.
    let stopsReading: Int
    /// How many times more often than any other a pull that is gone sends its events: so a walk reaches them while the
    /// next pull of its file runs.
    let staleEvents: Int
    /// What 50 more walks begin with, to reach a state that takes more steps in order than the weights make likely:
    /// each step is the last action of its kind the walk can take, and is skipped when it can take none.
    let lead: [Lead]
    let content: ModelContent

    init(
        offers: [Offer], budget: Int, probes: Bool = true, stopsReading: Int = 1, staleEvents: Int = 1,
        lead: [Lead] = [], readLimit: Int = .max, content: [String: ModelContent.Entry]
    ) {
        self.offers = offers
        self.budget = budget
        self.probes = probes
        self.stopsReading = stopsReading
        self.staleEvents = staleEvents
        self.lead = lead
        self.content = ModelContent(
            entries: Dictionary(uniqueKeysWithValues: content.map { (Array($0.utf8), $1) }), readLimit: readLimit)
    }
}

private enum Lead: Hashable {
    case publish, withdraw, lookup, open, read, interrupt, release

    func matches(_ action: Action) -> Bool {
        switch (self, action) {
        case (.publish, .publish), (.withdraw, .withdraw), (.lookup, .lookup), (.open, .open), (.read, .read),
            (.interrupt, .interrupt), (.release, .release):
            true
        default: false
        }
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

    /// The permission bits its offer states.
    var mode: UInt32 { isFolder ? 0o755 : 0o604 }
    /// The modification time its offer states.
    var time: FileTime { FileTime(seconds: 1_600_000_000 + Int64(index), nanoseconds: 7) }
}

/// Landed content: files whose bytes the model computes, folders and symlinks, each at an absolute path, a read of
/// which gives no more than `readLimit` bytes. A file's path followed by `#` and a number names the file as a later
/// version of it holds it: as long, other bytes. A descriptor names a path for good, so opening and closing change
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

    /// `path` as version `version` of it names it.
    static func path(_ path: [UInt8], version: Int) -> [UInt8] {
        version == 0 ? path : path + [0x23] + Array(String(version).utf8)
    }

    /// The path a versioned path names a version of, and the version.
    private static func split(_ path: [UInt8]) -> (base: [UInt8], version: Int) {
        guard let mark = path.lastIndex(of: 0x23),
            let version = Int(String(decoding: path[(mark + 1)...], as: UTF8.self))
        else { return (path, 0) }
        return (Array(path[..<mark]), version)
    }

    /// The bytes a file holds from `offset`, no more than `count`; nil for anything but a file.
    func bytes(at path: [UInt8], from offset: Int, count: Int) -> [UInt8]? {
        let (base, version) = Self.split(path)
        let (stored, seed): (Int, UInt8)
        switch entries[base] {
        case .file(let size, let fileSeed): (stored, seed) = (size, fileSeed)
        case .truncated(_, let fileSeed, let held): (stored, seed) = (held, fileSeed)
        default: return nil
        }
        // 41 is odd, so every version up to 255 changes every byte.
        let versionSeed = seed &+ UInt8(truncatingIfNeeded: version &* 41)
        guard offset < stored else { return [] }
        return (offset..<min(offset + count, stored)).map { Self.byte(seed: versionSeed, at: $0) }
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
        let base = Self.split(path).base
        guard let entry = entries[base], let index = paths.firstIndex(of: base) else { return nil }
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
        let (version, index) = (Int(directory) - 100).quotientAndRemainder(dividingBy: 10_000)
        guard paths.indices.contains(index) else { throw TreeFileSystemError(code: EBADF) }
        return Self.path(paths[index], version: version) + [0x2F] + name
    }

    private func descriptor(_ path: [UInt8]) -> Int32 {
        let (base, version) = Self.split(path)
        return Int32(100 + version * 10_000 + (paths.firstIndex(of: base) ?? -100))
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
        switch entries[Self.split(path).base] {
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

/// A file a model pull is landing: it reads the bytes of version `version` of the model file below what the pull has
/// landed so far, and nothing past them, as a file whose tail is not written yet reads. The walk is single-threaded.
private final class ModelArrivingFile: FUSEArrivingFile, @unchecked Sendable {
    let path: [UInt8]
    let content: ModelContent
    var landed = 0
    private(set) var closed = false

    init(path: [UInt8], version: Int, content: ModelContent) {
        self.path = ModelContent.path(path, version: version)
        self.content = content
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) -> Int? {
        guard !closed else { return nil }
        let count = max(0, min(buffer.count, landed - Int(offset)))
        guard let bytes = content.bytes(at: path, from: Int(offset), count: count) else { return nil }
        for (index, byte) in bytes.enumerated() { buffer[index] = byte }
        return bytes.count
    }

    func close() { closed = true }
}

private enum Action: CustomStringConvertible {
    case publish(Int)
    case withdraw(FUSERegistration)
    /// The current pull of a file hands it over.
    case arrive(FUSEItem)
    /// The current pull of a file lands through byte `to`.
    case advance(FUSEItem, to: Int)
    /// The current pull of an item ends, landed or failed.
    case end(FUSEItem, landed: Bool)
    /// Events of a pull of an item the filesystem already cancelled or let go.
    case stale(FUSEItem, attempt: UInt64)
    case close
    case lookup(UInt64, [UInt8])
    case getattr(UInt64)
    case readlink(UInt64)
    case open(UInt64)
    /// The open of handle `handle`, answered without `FOPEN_KEEP_CACHE`, drops what the kernel kept of its file and
    /// returns.
    case openReturns(UInt64)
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

    /// Whether it opens, reads or stops a reader, or moves a pull: what ``Scenario/stopsReading`` weighs.
    var stopsReading: Bool {
        switch self {
        case .interrupt, .release, .arrive, .advance, .open, .read: true
        default: false
        }
    }

    var isStale: Bool {
        if case .stale = self { true } else { false }
    }

    var description: String {
        func name(_ item: FUSEItem) -> String { "\(String(decoding: item.offer, as: UTF8.self))/\(item.index)" }
        switch self {
        case .publish(let index): return "publish offer #\(index)"
        case .withdraw(let registration): return "withdraw \(String(decoding: registration.offer, as: UTF8.self))"
        case .arrive(let item): return "the pull of \(name(item)) hands it over"
        case .advance(let item, let to): return "the pull of \(name(item)) lands through \(to)"
        case .end(let item, let landed): return "the pull of \(name(item)) \(landed ? "lands" : "fails")"
        case .stale(let item, let attempt): return "events of \(name(item))'s pull #\(attempt), which is gone"
        case .close: return "close"
        case .lookup(let node, let name): return "LOOKUP \(String(decoding: name, as: UTF8.self)) in \(node)"
        case .getattr(let node): return "GETATTR \(node)"
        case .readlink(let node): return "READLINK \(node)"
        case .open(let node): return "OPEN \(node)"
        case .openReturns(let handle): return "the open of fh \(handle) drops the cache and returns"
        case .read(let handle, let offset): return "READ fh \(handle) at \(offset)"
        case .release(let handle): return "RELEASE fh \(handle)"
        case .opendir(let node): return "OPENDIR \(node)"
        case .readdir(let handle, let size): return "READDIR fh \(handle), \(size) bytes"
        case .readdirToEnd(let handle, let size): return "READDIR fh \(handle) to its end, \(size) bytes each"
        case .releasedir(let handle): return "RELEASEDIR fh \(handle)"
        case .forget(let node): return "FORGET \(node)"
        case .interrupt(let unique): return "INTERRUPT \(unique)"
        case .statfs: return "STATFS"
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

/// An item's pull as the model clipboard runs it, and the version of the file each attempt at it reads: a later one
/// after every cancel, as though the file changed on the far side meanwhile.
private enum PullState {
    /// None runs; the next reads version `version`.
    case idle(version: Int)
    /// Attempt `attempt` runs, reading version `version`: a file handed over as `file` once it is.
    case running(attempt: UInt64, version: Int, file: ModelArrivingFile?)
    case landed(version: Int)
    /// It failed, or its offer was withdrawn, reading version `version`, which is what the kernel may have kept of it.
    case failed(version: Int)

    /// The version the pull that runs, landed or failed reads, or the next one will.
    var version: Int {
        switch self {
        case .idle(let version), .running(_, let version, _), .landed(let version), .failed(let version): version
        }
    }
}

/// A request the model kernel waits on.
private enum Waiting {
    case lookup([[UInt8]])
    case read(handle: UInt64, path: [[UInt8]], offset: UInt64)
    case opendir(UInt64, [[UInt8]])
}

private struct World {
    let scenario: Scenario
    var fileSystem: FUSEFileSystem<ModelContent>
    /// Each standing registration.
    var registrations: [FUSERegistration] = []
    var nextOffer = 0
    var pulls: [FUSEItem: PullState] = [:]
    /// Each pull the filesystem cancelled or let go, by item.
    var gone: [FUSEItem: [UInt64]] = [:]
    var closed = false
    /// The inputs still taken after close.
    var afterClose = 8
    var budget: Int
    var nodes: [UInt64: KernelNode] = [1: KernelNode(path: [], lookups: 1)]
    /// Every node id ever given out, and the path it names: (a) checks none names two.
    var named: [UInt64: [[UInt8]]] = [1: []]
    /// Each held request.
    var held: [UInt64: Waiting] = [:]
    /// Each open file handle, by the node it opens.
    var files: [UInt64: UInt64] = [:]
    /// Each handle whose open was answered without `FOPEN_KEEP_CACHE` and has not returned, by the node it opens.
    var opening: [UInt64: UInt64] = [:]
    /// What the kernel keeps of each pulled file, by node: the version each READ at an offset answered.
    var cache: [UInt64: [UInt64: Int]] = [:]
    var listings: [UInt64: Listing] = [:]
    var statted = false
    /// The paths a name the model does not hold was looked up in, once each.
    var probed: Set<[[UInt8]]> = []

    static let unknown = Array("zz".utf8)
    /// The bytes each READ asks for.
    static let readSize: UInt32 = 4_096

    init(_ scenario: Scenario) {
        self.scenario = scenario
        budget = scenario.budget
        fileSystem = FUSEFileSystem(
            content: scenario.content, uid: 501, gid: 20, mounted: FileTime(seconds: 1_000, nanoseconds: 0))
        for offer in scenario.offers {
            for item in offer.items { pulls[FUSEItem(offer: offer.name, index: item.index)] = .idle(version: 0) }
        }
    }

    // MARK: Expectations

    private func offer(_ name: [UInt8]) -> Offer? { scenario.offers.first { $0.name == name } }

    /// Whether a registration holds `offer`.
    private func stands(_ offer: [UInt8]) -> Bool { registrations.contains { $0.offer == offer } }

    private func item(_ path: [[UInt8]]) -> Item? {
        guard path.count >= 3, let offer = offer(path[0]) else { return nil }
        return offer.items.first { Array(String($0.index).utf8) == path[1] && $0.name == path[2] }
    }

    private func reference(_ path: [[UInt8]]) -> FUSEItem? {
        item(path).map { FUSEItem(offer: path[0], index: $0.index) }
    }

    /// Where an entry at `path`, depth 3 or more, landed.
    private func staging(_ path: [[UInt8]]) -> [UInt8]? {
        guard let item = item(path) else { return nil }
        return path.dropFirst(3).reduce(item.staging) { $0 + [0x2F] + $1 }
    }

    /// A file item's size, as its offer states it.
    private func size(_ item: Item) -> Int {
        Int(scenario.content.status(at: item.staging)?.size ?? 0)
    }

    /// The attributes `path` has: an item's stated ones, a landed entry's own; nil where it names nothing.
    private func attributes(_ path: [[UInt8]]) -> (mode: UInt32, size: UInt64)? {
        switch path.count {
        case 0, 1: return (0o040100, 0)
        case 2: return (0o040500, 0)
        case 3:
            guard let item = item(path) else { return nil }
            return item.isFolder ? (0o040000 | item.mode, 0) : (0o100000 | item.mode, UInt64(size(item)))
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

    /// The path of the held request `unique` waits on, and whether it waits on `item`'s pull.
    private func waits(_ waiting: Waiting, on item: FUSEItem) -> Bool {
        let path: [[UInt8]]
        switch waiting {
        case .lookup(let lookedUp): path = Array(lookedUp.dropLast())
        case .read(_, let read, _): path = read
        case .opendir(_, let listed): path = listed
        }
        return path.count == 3 && reference(path) == item
    }

    // MARK: Actions

    func actions() -> [Action] {
        guard !closed else { return afterClose > 0 ? inputsAfterClose() : [] }
        var actions: [Action] = [.close]
        if nextOffer < scenario.offers.count { actions.append(.publish(nextOffer)) }
        for registration in registrations { actions.append(.withdraw(registration)) }
        for (item, state) in pulls.sorted(by: { Self.order($0.key, $1.key) }) {
            guard case .running(_, _, let file) = state, let model = self.model(item) else { continue }
            if model.isFolder {
                actions += [.end(item, landed: true), .end(item, landed: false)]
                continue
            }
            guard let file else {
                // A pull the item's hold joined, rather than started, lands without handing its file over.
                actions += [.arrive(item), .end(item, landed: false), .end(item, landed: true)]
                continue
            }
            let size = self.size(model)
            if file.landed < size {
                actions += [.advance(item, to: min(size, file.landed + 1_000)), .advance(item, to: size)]
            } else {
                actions.append(.end(item, landed: true))
            }
            actions.append(.end(item, landed: false))
        }
        for (item, attempts) in gone.sorted(by: { Self.order($0.key, $1.key) }) {
            if let attempt = attempts.last { actions.append(.stale(item, attempt: attempt)) }
        }
        for unique in held.keys.sorted() { actions.append(.interrupt(unique)) }
        // The kernel looks a name up only while it holds none of it and no lookup of it is held; looking one up
        // costs no budget, and an offer's again, as the kernel does at each walk, does.
        for id in nodes.keys.sorted() {
            guard let node = nodes[id] else { continue }
            for name in childNames(node.path) where !isLookingUp(node.path + [name]) {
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
            // The kernel holds a node while a file or listing of it is open, or a node below it, or a request in or
            // below it, is held.
            let below = { (path: [[UInt8]]) in
                path.count > node.path.count && Array(path.prefix(node.path.count)) == node.path
            }
            let pinned =
                files.values.contains(id) || opening.values.contains(id) || listings.values.contains { $0.node == id }
                || nodes.values.contains { below($0.path) }
                || held.values.contains { Self.path(of: $0) == node.path || below(Self.path(of: $0)) }
            if id != 1, scenario.probes { actions.append(.getattr(id)) }
            if id != 1, !pinned { actions.append(.forget(id)) }
            if let model = item(node.path), node.path.count == 3 {
                actions.append(model.isFolder ? .opendir(id) : .open(id))
                continue
            }
            guard node.path.count > 3, let staging = staging(node.path) else {
                actions.append(.opendir(id))
                continue
            }
            switch scenario.content.entries[staging] {
            case .file, .truncated: actions.append(.open(id))
            case .directory: actions.append(.opendir(id))
            case .symlink: actions.append(.readlink(id))
            case nil: break
            }
        }
        for handle in opening.keys.sorted() { actions.append(.openReturns(handle)) }
        for handle in files.keys.sorted() {
            // The kernel reads a file only below the size its attributes give.
            guard let path = nodes[files[handle] ?? 0]?.path, let size = attributes(path)?.size else { continue }
            let last: [UInt64] = path.count == 3 ? [size > 100 ? size - 100 : 0] : []
            for offset in Set([0, 4_500] + last).sorted() where offset < size {
                actions.append(.read(handle, offset: offset))
            }
            // The kernel sends a file's RELEASE only once no READ of it is waiting.
            if !held.values.contains(where: { if case .read(handle, _, _) = $0 { true } else { false } }) {
                actions.append(.release(handle))
            }
        }
        for (handle, listing) in listings.sorted(by: { $0.key < $1.key }) {
            if !listing.done {
                actions += [
                    .readdir(handle, size: 100), .readdir(handle, size: 4_096), .readdirToEnd(handle, size: 100),
                ]
            }
            actions.append(.releasedir(handle))
        }
        return actions + Array(repeating: actions.filter(\.stopsReading), count: scenario.stopsReading - 1).joined()
            + Array(repeating: actions.filter(\.isStale), count: scenario.staleEvents - 1).joined()
    }

    private static func order(_ lhs: FUSEItem, _ rhs: FUSEItem) -> Bool {
        lhs.index < rhs.index || (lhs.index == rhs.index && lhs.offer.lexicographicallyPrecedes(rhs.offer))
    }

    private func model(_ item: FUSEItem) -> Item? {
        offer(item.offer)?.items.first { $0.index == item.index }
    }

    private func isLookingUp(_ path: [[UInt8]]) -> Bool {
        held.values.contains { if case .lookup(path) = $0 { true } else { false } }
    }

    /// One of every input after close: the pulls it left, withdrawals, publications, and a request of each kind.
    private func inputsAfterClose() -> [Action] {
        var actions: [Action] = scenario.offers.indices.map { .publish($0) }
        for (item, state) in pulls.sorted(by: { Self.order($0.key, $1.key) }) {
            guard case .running = state else { continue }
            actions += [.arrive(item), .advance(item, to: 1), .end(item, landed: true), .end(item, landed: false)]
        }
        for registration in registrations { actions.append(.withdraw(registration)) }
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
            guard let registration = publish(offer) else { return "publishing \(action) gave no registration" }
            registrations.append(registration)
            return nil
        case .withdraw(let registration):
            guard let index = registrations.firstIndex(of: registration) else { return nil }
            registrations.remove(at: index)
            var expected: [UInt64: Expected] = [:]
            for (unique, waiting) in held where Self.path(of: waiting).first == registration.offer {
                expected[unique] = .error(.inputOutput)
            }
            var closing: [ModelArrivingFile] = []
            for (item, state) in pulls where item.offer == registration.offer {
                switch state {
                case .idle(let version):
                    pulls[item] = .failed(version: version)
                case .running(let attempt, let version, let file):
                    pulls[item] = .failed(version: version)
                    gone[item, default: []].append(attempt)
                    if let file { closing.append(file) }
                case .landed, .failed:
                    break
                }
            }
            let violation = answers(fileSystem.handle(.withdraw(registration)), expecting: expected)
            if let open = closing.first(where: { !$0.closed }) { return "(b) the withdrawal left \(open.path) open" }
            return violation
        case .arrive(let item):
            guard case .running(let attempt, let version, .none) = pulls[item], let model = model(item) else {
                return nil
            }
            let file = ModelArrivingFile(path: model.staging, version: version, content: scenario.content)
            pulls[item] = .running(attempt: attempt, version: version, file: file)
            return answers(fileSystem.handle(.arrived(item, attempt: attempt, file: file)), expecting: [:])
        case .advance(let item, let to):
            guard case .running(let attempt, _, let file?) = pulls[item] else { return nil }
            file.landed = to
            return answers(
                fileSystem.handle(.advanced(item, attempt: attempt, readable: UInt64(to))),
                expecting: expectedReads(of: item))
        case .end(let item, let landed):
            guard case .running(let attempt, let version, let file) = pulls[item], let model = model(item) else {
                return nil
            }
            pulls[item] = landed ? .landed(version: version) : .failed(version: version)
            var expected: [UInt64: Expected] = [:]
            if model.isFolder {
                for (unique, waiting) in held where waits(waiting, on: item) {
                    expected[unique] = landed ? .landed(waiting) : .error(.inputOutput)
                }
            } else {
                expected = expectedReads(of: item)
            }
            let path = ModelContent.path(model.staging, version: version)
            let violation = answers(
                fileSystem.handle(.ended(item, attempt: attempt, path: landed ? path : nil)), expecting: expected)
            if !landed, let file, !file.closed { return "(b) a failed pull left \(model.staging) open" }
            return violation
        case .stale(let item, let attempt):
            // A version no pull of the item reads: bytes of it answered anywhere are the gone pull's.
            guard let model = model(item) else { return nil }
            let file = ModelArrivingFile(path: model.staging, version: 200, content: scenario.content)
            file.landed = size(model)
            for input in [
                FUSEFileSystem<ModelContent>.Input.arrived(item, attempt: attempt, file: file),
                .advanced(item, attempt: attempt, readable: UInt64(size(model))),
                .ended(item, attempt: attempt, path: ModelContent.path(model.staging, version: 200)),
            ] {
                if let violation = answers(fileSystem.handle(input), expecting: [:]) {
                    return "events of a pull that is gone: \(violation)"
                }
            }
            return file.closed ? nil : "(b) a file a gone pull handed over was left open"
        case .close:
            closed = true
            let open = pulls.values.compactMap { state -> ModelArrivingFile? in
                if case .running(_, _, let file?) = state { file } else { nil }
            }
            let violation = answers(fileSystem.handle(.close), expecting: held.mapValues { _ in .error(.inputOutput) })
            if open.contains(where: { !$0.closed }) { return "(b) close left a file being landed open" }
            return violation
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

    private static func path(of waiting: Waiting) -> [[UInt8]] {
        switch waiting {
        case .lookup(let path), .read(_, let path, _), .opendir(_, let path): path
        }
    }

    private mutating func publish(_ offer: Offer) -> FUSERegistration? {
        let items = offer.items.map { item in
            FUSEPublishedItem(
                index: item.index, name: item.name, kind: item.isFolder ? .folder : .file(size: UInt64(size(item))),
                mode: item.mode, modificationTime: item.time)
        }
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
        case .arrive(let item), .stale(let item, _):
            guard let model = model(item) else { return nil }
            let file = ModelArrivingFile(path: model.staging, version: 0, content: scenario.content)
            outputs = fileSystem.handle(.arrived(item, attempt: 1, file: file))
            if !file.closed { return "(b) a file handed over after close was left open" }
        case .advance(let item, let to):
            outputs = fileSystem.handle(.advanced(item, attempt: 1, readable: UInt64(to)))
        case .end(let item, let landed):
            outputs = fileSystem.handle(.ended(item, attempt: 1, path: landed ? model(item)?.staging : nil))
        case .close:
            outputs = fileSystem.handle(.close)
        case .lookup(let node, let name): outputs = request(.lookup(name: name), node: node)
        case .getattr(let node): outputs = request(.getattr, node: node)
        case .readlink(let node): outputs = request(.readlink, node: node)
        case .open(let node): outputs = request(.open(flags: 0), node: node)
        case .openReturns: return nil
        case .read(let handle, let offset):
            outputs = request(.read(handle: handle, offset: offset, size: Self.readSize), node: files[handle] ?? 1)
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

    // MARK: Replies

    /// What a request must get.
    private enum Expected {
        case entry([[UInt8]])
        case bytes([UInt8])
        case error(FUSEErrno)
        /// What a held request waiting on a folder gets once it lands: a listing opened, or the lookup answered.
        case landed(Waiting)
    }

    /// What a READ of `path` at `offset` gets now: its reply, or nil when it waits, with the pull it starts.
    private func readOutcome(_ path: [[UInt8]], offset: UInt64) -> (Expected?, startsPull: Bool) {
        guard var staging = staging(path) else { return (.error(.stale), false) }
        let pulled = path.count == 3 ? reference(path) : nil
        if let version = pulled.flatMap({ pulls[$0]?.version }) {
            staging = ModelContent.path(staging, version: version)
        }
        let count = Int(Self.readSize)
        let landedBytes: Expected =
            scenario.content.read(at: staging, from: Int(offset), count: count).map {
                .bytes($0)
            } ?? .error(.inputOutput)
        guard let pulled, let model = item(path), !model.isFolder else { return (landedBytes, false) }
        let size = UInt64(self.size(model))
        switch pulls[pulled] {
        case .failed?, nil: return (.error(.inputOutput), false)
        case .landed?: return (landedBytes, false)
        case .idle?: return (nil, true)
        case .running(_, _, let file)?:
            let end = min(offset + UInt64(count), size)
            guard let file, end < size, UInt64(file.landed) >= end else { return (nil, false) }
            return (landedBytes, false)
        }
    }

    /// The replies the READs held on `item`'s file get now.
    private func expectedReads(of item: FUSEItem) -> [UInt64: Expected] {
        var expected: [UInt64: Expected] = [:]
        for (unique, waiting) in held {
            guard case .read(_, let path, let offset) = waiting, reference(path) == item, path.count == 3,
                case (let reply?, _) = readOutcome(path, offset: offset)
            else { continue }
            expected[unique] = reply
        }
        return expected
    }

    /// The replies `outputs` carry are exactly `expected`, and they ask for no pull and no cancel.
    private mutating func answers(
        _ outputs: [FUSEFileSystem<ModelContent>.Output], expecting expected: [UInt64: Expected]
    ) -> String? {
        let replies = outputs.compactMap { output -> [UInt8]? in
            if case .reply(let bytes) = output { bytes } else { nil }
        }
        guard replies.count == outputs.count else { return "(c) a pull or a cancel asked for unasked: \(outputs)" }
        return check(replies, expecting: expected)
    }

    /// The replies `replies` are exactly `expected`.
    private mutating func check(_ replies: [[UInt8]], expecting expected: [UInt64: Expected]) -> String? {
        var expected = expected
        for bytes in replies {
            let reader = FUSEReader(bytes)
            let unique = reader.u64(8)
            guard let expectation = expected.removeValue(forKey: unique) else {
                if case .read(_, let path, let offset)? = held[unique] {
                    return "(a) READ of \(path) at \(offset) answered before every byte it asks for landed"
                }
                return "(b) a reply to \(unique), which nothing waits on"
            }
            let waiting = held.removeValue(forKey: unique)
            let error = Int32(bitPattern: reader.u32(4))
            switch expectation {
            case .error(let errno):
                guard error == -errno.rawValue else { return "(b) \(unique) answered \(error), not -\(errno.rawValue)" }
            case .entry(let path):
                guard error == 0 else { return "(b) the lookup of \(path) failed \(error)" }
                if let violation = check(bytes, path: path) { return "(a) \(violation)" }
                gave(bytes, path: path)
            case .bytes(let content):
                let body = Array(bytes.dropFirst(16))
                guard error == 0, body == content else {
                    let path = waiting.map(Self.path(of:)) ?? []
                    let offset = if case .read(_, _, let offset)? = waiting { offset } else { UInt64(0) }
                    return error == 0
                        ? "(a) READ of \(path) at \(offset) gave \(body.count) bytes, not the file's \(content.count)"
                        : "(a) READ of \(path) at \(offset) failed \(error), not the file's \(content.count) bytes"
                }
                if case .read(let handle, let path, let offset)? = waiting {
                    keep(body, read: path, offset, by: handle)
                }
            case .landed(.lookup(let path)):
                let exists = staging(path).flatMap { scenario.content.status(at: $0) } != nil
                if exists {
                    guard error == 0 else { return "(b) the held lookup of \(path) failed \(error)" }
                    if let violation = check(bytes, path: path) { return "(a) \(violation)" }
                    gave(bytes, path: path)
                } else if error != -FUSEErrno.noEntry.rawValue {
                    return "(b) the held lookup of \(path) answered \(error), not ENOENT"
                }
            case .landed(.opendir(let id, let path)):
                guard error == 0 else { return "(b) the held listing of \(path) failed \(error)" }
                listings[FUSEReader(Array(bytes.dropFirst(16))).u64(0)] = Listing(
                    node: id,
                    expected: [[0x2E], [0x2E, 0x2E]]
                        + childNames(path, listing: true).dropFirst().sorted {
                            $0.lexicographicallyPrecedes($1)
                        })
            case .landed(.read):
                return "(b) a held READ waited on a folder"
            }
        }
        guard expected.isEmpty else { return "(b) \(expected.keys.sorted()) got no reply" }
        return nil
    }

    /// The kernel keeps `bytes`, which a READ of `path` at `offset` through `handle` answered, when they are a pulled
    /// file's, as of the version its pull reads.
    private mutating func keep(_ bytes: [UInt8], read path: [[UInt8]], _ offset: UInt64, by handle: UInt64) {
        guard !bytes.isEmpty, path.count == 3, let id = files[handle],
            let version = reference(path).flatMap({ pulls[$0]?.version })
        else { return }
        cache[id, default: [:]][offset] = version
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

    /// One reply's body, or why there is none.
    private enum Single {
        case body([UInt8])
        case failure(String)
    }

    /// Splits `outputs` into its replies and the one pull it asks for, which must be of `item`, held to its version.
    private mutating func pulled(_ outputs: [FUSEFileSystem<ModelContent>.Output], of item: FUSEItem?) -> (
        replies: [[UInt8]], violation: String?
    ) {
        var replies: [[UInt8]] = []
        var pulls = 0
        for output in outputs {
            switch output {
            case .reply(let bytes): replies.append(bytes)
            case .cancel: return ([], "(f) a cancel outside a RELEASE: \(output)")
            case .pull(let asked, let attempt):
                pulls += 1
                guard let item, asked == item, case .idle(let version)? = self.pulls[item] else {
                    return ([], "(c) a pull started where none may: \(output)")
                }
                self.pulls[item] = .running(attempt: attempt, version: version, file: nil)
            }
        }
        guard pulls == (item == nil ? 0 : 1) else {
            return ([], "(c) \(pulls) pulls where \(item == nil ? 0 : 1) should start")
        }
        return (replies, nil)
    }

    private mutating func kernelRequest(_ action: Action) -> String? {
        let unique = freeUnique
        switch action {
        case .lookup(let parent, let name):
            guard let parentPath = nodes[parent]?.path else { return nil }
            if name == Self.unknown { probed.insert(parentPath) }
            return lookedUp(parentPath + [name], request(.lookup(name: name), node: parent), unique)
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
            let outputs = request(.open(flags: 0), node: id)
            if path.count == 3, let item = reference(path), case .failed? = pulls[item] {
                return answers(outputs, expecting: [unique: .error(.inputOutput)])
            }
            switch single(outputs, unique) {
            case .failure(let failure): return "OPEN of \(path): \(failure)"
            case .body(let body):
                let reader = FUSEReader(body)
                let handle = reader.u64(0)
                guard files[handle] == nil, opening[handle] == nil, listings[handle] == nil else {
                    return "OPEN gave handle \(handle) again"
                }
                // `FOPEN_KEEP_CACHE` (fuse.h).
                guard reader.u32(8) & 1 << 1 == 0 else {
                    let version = reference(path).flatMap { pulls[$0]?.version }
                    if let kept = cache[id]?.values.first(where: { $0 != version }) {
                        return
                            "(a) OPEN of \(path) kept the cache, which holds bytes of version \(kept), not \(version ?? 0)"
                    }
                    files[handle] = id
                    return nil
                }
                opening[handle] = id
                return nil
            }
        case .openReturns(let handle):
            guard let id = opening.removeValue(forKey: handle) else { return nil }
            cache[id] = nil
            files[handle] = id
            return nil
        case .read(let handle, let offset):
            guard let id = files[handle], let path = nodes[id]?.path else { return nil }
            if let kept = cache[id]?[offset] {
                // The kernel answers from what it kept, asking nothing.
                let version = reference(path).flatMap { pulls[$0]?.version }
                guard kept == version else {
                    return
                        "(a) READ of \(path) at \(offset) gave the kept bytes of version \(kept), not \(version ?? 0)"
                }
                return nil
            }
            let outputs = request(.read(handle: handle, offset: offset, size: Self.readSize), node: id)
            let (expected, startsPull) = readOutcome(path, offset: offset)
            let (replies, violation) = pulled(outputs, of: startsPull ? reference(path) : nil)
            if let violation { return violation }
            guard let expected else {
                held[unique] = .read(handle: handle, path: path, offset: offset)
                return replies.isEmpty ? nil : "(a) READ of \(path) at \(offset) answered before its bytes landed"
            }
            held[unique] = .read(handle: handle, path: path, offset: offset)
            return check(replies, expecting: [unique: expected])
        case .release(let handle):
            guard let id = files.removeValue(forKey: handle), let path = nodes[id]?.path else { return nil }
            let outputs = request(.release(handle: handle), node: id)
            var cancelled: [FUSEFileSystem<ModelContent>.Output] = []
            if path.count == 3, let item = reference(path), !files.values.contains(id), !opening.values.contains(id),
                case .running(let attempt, let version, let file)? = pulls[item]
            {
                cancelled = [.cancel(item, attempt: attempt)]
                // The file may change before it is pulled again.
                pulls[item] = .idle(version: version + 1)
                gone[item, default: []].append(attempt)
                if let file, !file.closed { return "(f) the cancelled pull of \(path) left its file open" }
            }
            let cancels = outputs.filter { if case .cancel = $0 { true } else { false } }
            guard cancels == cancelled else { return "(f) RELEASE of \(path) cancelled \(cancels), not \(cancelled)" }
            switch single(outputs.filter { if case .reply = $0 { true } else { false } }, unique) {
            case .failure(let failure): return "RELEASE: \(failure)"
            case .body: return nil
            }
        case .opendir(let id):
            guard let path = nodes[id]?.path else { return nil }
            let outputs = request(.opendir, node: id)
            guard path.count >= 2 else {
                if case .failure(let failure) = single(outputs, unique),
                    failure == "error \(FUSEErrno.accessDenied.rawValue)"
                {
                    return nil
                }
                return "the root or an offer was listed: \(outputs)"
            }
            if path.count == 3, let folder = reference(path), let model = item(path), model.isFolder {
                switch pulls[folder] {
                case .idle?, .running?:
                    let starts: FUSEItem? = if case .idle? = pulls[folder] { folder } else { nil }
                    let (replies, violation) = pulled(outputs, of: starts)
                    if let violation { return violation }
                    held[unique] = .opendir(id, path)
                    return replies.isEmpty ? nil : "(b) the listing of \(path) was answered before it landed"
                case .failed?, nil:
                    return answers(outputs, expecting: [unique: .error(.inputOutput)])
                case .landed?:
                    break
                }
            }
            switch single(outputs, unique) {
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
            // The kernel's inode goes, and its pages with it.
            cache[id] = nil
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
    ) -> String? {
        let standing = stands(path[0])
        var expectation: Expected
        switch path.count {
        case 1:
            expectation = standing ? .entry(path) : .error(.noEntry)
        case 2:
            let exists = offer(path[0])?.items.contains { Array(String($0.index).utf8) == path[1] } ?? false
            expectation = standing && exists ? .entry(path) : .error(.noEntry)
        case 3:
            expectation = standing && item(path) != nil ? .entry(path) : .error(.noEntry)
        default:
            // A lookup inside a folder item waits for it to land, and starts its landing when none runs.
            let folder = Array(path.prefix(3))
            if path.count == 4, let item = reference(folder) {
                switch pulls[item] {
                case .idle?, .running?:
                    let starts: FUSEItem? = if case .idle? = pulls[item] { item } else { nil }
                    let (replies, violation) = pulled(outputs, of: starts)
                    if let violation { return violation }
                    held[unique] = .lookup(path)
                    return replies.isEmpty ? nil : "(b) a lookup in \(folder) was answered before it landed"
                case .failed?, nil:
                    return answers(outputs, expecting: [unique: .error(.inputOutput)])
                case .landed?:
                    break
                }
            }
            let exists = staging(path).flatMap { scenario.content.status(at: $0) } != nil
            expectation = exists ? .entry(path) : .error(.noEntry)
        }
        held[unique] = .lookup(path)
        return answers(outputs, expecting: [unique: expectation])
    }
}

#endif
