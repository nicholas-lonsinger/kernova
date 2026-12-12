#if canImport(Darwin) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

import KernovaFileTree

// The part of the kernel's FUSE protocol a read-only filesystem speaks, by `include/uapi/linux/fuse.h`: every
// structure at the layout it has from protocol 7.23, where `fuse_init_out` reached its 64 bytes, through 7.46, the
// newest a negotiation here settles on. The protocol's byte order is the host's, which is little-endian on every
// platform this builds for.

/// The request a FUSE kernel sent, as the filesystem answers it.
public enum FUSERequest: Equatable, Sendable {
    /// `FUSE_INIT`: the kernel's protocol and what it offers.
    case initialize(FUSEInitRequest)
    /// `FUSE_LOOKUP` of `name` in the header's node.
    case lookup(name: [UInt8])
    /// `FUSE_FORGET` or `FUSE_BATCH_FORGET`: the kernel drops lookups it holds. No reply.
    case forget([FUSEForget])
    /// `FUSE_GETATTR` of the header's node.
    case getattr
    /// `FUSE_READLINK` of the header's node.
    case readlink
    /// `FUSE_OPEN` of the header's node with `open(2)`'s `flags`.
    case open(flags: UInt32)
    /// `FUSE_READ` of `size` bytes at `offset` through `handle`.
    case read(handle: UInt64, offset: UInt64, size: UInt32)
    /// `FUSE_FLUSH`: a descriptor on the file closed.
    case flush
    /// `FUSE_RELEASE` of `handle`.
    case release(handle: UInt64)
    /// `FUSE_OPENDIR` of the header's node.
    case opendir
    /// `FUSE_READDIR` of at most `size` bytes of entries from cookie `offset` through `handle`.
    case readdir(handle: UInt64, offset: UInt64, size: UInt32)
    /// `FUSE_RELEASEDIR` of `handle`.
    case releasedir(handle: UInt64)
    /// `FUSE_STATFS`.
    case statfs
    /// `FUSE_INTERRUPT` of the request `target`. No reply of its own.
    case interrupt(target: UInt64)
    /// Any other opcode.
    case unsupported(opcode: UInt32)
}

/// One lookup count the kernel drops.
public struct FUSEForget: Equatable, Sendable {
    /// The node.
    public let node: UInt64
    /// How many lookups of it the kernel drops.
    public let count: UInt64
}

/// `fuse_in_header`'s fields the filesystem reads.
public struct FUSERequestHeader: Equatable, Sendable {
    /// The request's id, which its reply names.
    public let unique: UInt64
    /// The node it is about.
    public let node: UInt64
    /// The asking process's user, group and process IDs.
    public let uid: UInt32
    public let gid: UInt32
    public let pid: UInt32
}

/// A request read from the device.
public struct FUSEIncoming: Equatable, Sendable {
    public let header: FUSERequestHeader
    public let request: FUSERequest

    /// The request `bytes`, one read of the device, hold; nil when they hold none: shorter than a header, or
    /// not the length the header states. A request whose arguments are short for its opcode decodes as
    /// `.unsupported`.
    public init?(_ bytes: [UInt8]) {
        let reader = FUSEReader(bytes)
        guard bytes.count >= FUSELayout.inHeader, Int(reader.u32(0)) == bytes.count else { return nil }
        header = FUSERequestHeader(
            unique: reader.u64(8), node: reader.u64(16), uid: reader.u32(24), gid: reader.u32(28),
            pid: reader.u32(32))
        let opcode = reader.u32(4)
        let body = FUSEReader(Array(bytes[FUSELayout.inHeader...]))
        request = Self.request(opcode: opcode, node: header.node, body) ?? .unsupported(opcode: opcode)
    }

    private static func request(opcode: UInt32, node: UInt64, _ body: FUSEReader) -> FUSERequest? {
        switch opcode {
        case FUSEOpcode.lookup:
            guard let end = body.bytes.firstIndex(of: 0) else { return nil }
            return .lookup(name: Array(body.bytes[..<end]))
        case FUSEOpcode.forget:
            guard body.count >= 8 else { return nil }
            return .forget([FUSEForget(node: node, count: body.u64(0))])
        case FUSEOpcode.batchForget:
            guard body.count >= 8 else { return nil }
            let count = Int(body.u32(0))
            guard body.count >= 8 + count * 16 else { return nil }
            return .forget((0..<count).map { FUSEForget(node: body.u64(8 + $0 * 16), count: body.u64(16 + $0 * 16)) })
        case FUSEOpcode.getattr: return .getattr
        case FUSEOpcode.readlink: return .readlink
        case FUSEOpcode.open:
            guard body.count >= 8 else { return nil }
            return .open(flags: body.u32(0))
        case FUSEOpcode.read:
            guard body.count >= FUSELayout.readIn else { return nil }
            return .read(handle: body.u64(0), offset: body.u64(8), size: body.u32(16))
        case FUSEOpcode.flush: return .flush
        case FUSEOpcode.release:
            guard body.count >= 8 else { return nil }
            return .release(handle: body.u64(0))
        case FUSEOpcode.opendir: return .opendir
        case FUSEOpcode.readdir:
            guard body.count >= FUSELayout.readIn else { return nil }
            return .readdir(handle: body.u64(0), offset: body.u64(8), size: body.u32(16))
        case FUSEOpcode.releasedir:
            guard body.count >= 8 else { return nil }
            return .releasedir(handle: body.u64(0))
        case FUSEOpcode.statfs: return .statfs
        case FUSEOpcode.initialize:
            guard body.count >= 16 else { return nil }
            return .initialize(
                FUSEInitRequest(
                    major: body.u32(0), minor: body.u32(4), maxReadahead: body.u32(8), flags: body.u32(12)))
        case FUSEOpcode.interrupt:
            guard body.count >= 8 else { return nil }
            return .interrupt(target: body.u64(0))
        default: return nil
        }
    }
}

/// The opcodes decoded (`enum fuse_opcode`).
enum FUSEOpcode {
    static let lookup: UInt32 = 1
    static let forget: UInt32 = 2
    static let getattr: UInt32 = 3
    static let readlink: UInt32 = 5
    static let open: UInt32 = 14
    static let read: UInt32 = 15
    static let statfs: UInt32 = 17
    static let release: UInt32 = 18
    static let flush: UInt32 = 25
    static let initialize: UInt32 = 26
    static let opendir: UInt32 = 27
    static let readdir: UInt32 = 28
    static let releasedir: UInt32 = 29
    static let interrupt: UInt32 = 36
    static let batchForget: UInt32 = 42
}

/// The sizes of the structures, at every protocol minor this speaks.
enum FUSELayout {
    static let inHeader = 40
    static let outHeader = 16
    static let readIn = 40
    static let attr = 88
    static let entryOut = 128
    static let attrOut = 104
    static let openOut = 16
    static let statfsOut = 80
    static let initOut = 64
    static let direntHeader = 24
}

/// An error a reply carries: Linux's number for it, which the kernel reads whatever platform encodes it.
public enum FUSEErrno: Int32, Equatable, Sendable {
    case noEntry = 2
    case interrupted = 4
    case inputOutput = 5
    case outOfMemory = 12
    case accessDenied = 13
    case notDirectory = 20
    case isDirectory = 21
    case invalid = 22
    case tooManyFilesInSystem = 23
    case tooManyFiles = 24
    case readOnly = 30
    case nameTooLong = 36
    case notImplemented = 38
    case tooManyLinks = 40
    case protocolError = 71
    case stale = 116

    /// The error `code`, an `errno` of the platform this runs on, names; `.inputOutput` for any without a case.
    public init(hostCode code: Int32) {
        switch code {
        case ENOENT: self = .noEntry
        case EINTR: self = .interrupted
        case ENOMEM: self = .outOfMemory
        case EACCES, EPERM: self = .accessDenied
        case ENOTDIR: self = .notDirectory
        case EISDIR: self = .isDirectory
        case EINVAL: self = .invalid
        case ENFILE: self = .tooManyFilesInSystem
        case EMFILE: self = .tooManyFiles
        case EROFS: self = .readOnly
        case ENAMETOOLONG: self = .nameTooLong
        case ELOOP: self = .tooManyLinks
        case ESTALE: self = .stale
        default: self = .inputOutput
        }
    }
}

/// A node's attributes, as `fuse_attr` carries them.
public struct FUSEAttributes: Hashable, Sendable {
    /// The node, which is also its inode number.
    public var node: UInt64
    /// The type and permission bits, `st_mode`.
    public var mode: UInt32
    public var size: UInt64
    public var links: UInt32
    public var uid: UInt32
    public var gid: UInt32
    /// The access, modification and change time alike.
    public var time: FileTime

    fileprivate func encode(into writer: inout FUSEWriter) {
        writer.u64(node)
        writer.u64(size)
        writer.u64((size + 511) / 512)
        for _ in 0..<3 { writer.u64(UInt64(bitPattern: time.seconds)) }
        for _ in 0..<3 { writer.u32(UInt32(truncatingIfNeeded: time.nanoseconds)) }
        writer.u32(mode)
        writer.u32(links)
        writer.u32(uid)
        writer.u32(gid)
        writer.u32(0)  // rdev
        writer.u32(0)  // blksize: the kernel's own, the page size
        writer.u32(0)  // flags
    }
}

/// A lookup's answer: the node, its attributes, and how long the kernel keeps the name and the attributes.
public struct FUSEEntry: Equatable, Sendable {
    public var attributes: FUSEAttributes
    /// Seconds the kernel keeps the name's lookup, and the attributes, before asking again.
    public var validSeconds: UInt64
}

/// One entry of a directory listing, as `fuse_dirent` carries it.
public struct FUSEDirent: Hashable, Sendable {
    public var node: UInt64
    /// The cookie a listing resumes after this entry from.
    public var cookie: UInt64
    /// The entry's type, `st_mode >> 12`: the `DT_*` value.
    public var type: UInt32
    public var name: [UInt8]

    /// The bytes it takes in a listing: its header and name, padded to 8 (`FUSE_DIRENT_SIZE`).
    public var encodedSize: Int { (FUSELayout.direntHeader + name.count + 7) & ~7 }

    fileprivate func encode(into writer: inout FUSEWriter) {
        let start = writer.bytes.count
        writer.u64(node)
        writer.u64(cookie)
        writer.u32(UInt32(name.count))
        writer.u32(type)
        writer.bytes += name
        writer.zeros(encodedSize - (writer.bytes.count - start))
    }
}

/// A reply the filesystem owes request `unique`, typed by what that request is answered with.
public struct FUSEPending<Answer>: Hashable, Sendable {
    public let unique: UInt64

    public init(_ unique: UInt64) {
        self.unique = unique
    }

    /// The reply carrying `error`, whatever the request; an error reply has no body.
    public func error(_ error: FUSEErrno) -> [UInt8] {
        FUSEWriter.message(unique, error: error) { _ in }
    }
}

/// What a request's reply carries besides an error.
public enum FUSEAnswer {
    /// Nothing: `FLUSH`, `RELEASE`, `RELEASEDIR`.
    public enum Empty {}
    /// `fuse_entry_out`: `LOOKUP`.
    public enum Entry {}
    /// `fuse_attr_out`: `GETATTR`.
    public enum Attributes {}
    /// `fuse_open_out`: `OPEN`, `OPENDIR`.
    public enum Opened {}
    /// A file's bytes: `READ`.
    public enum Bytes {}
    /// `fuse_dirent`s: `READDIR`.
    public enum Listing {}
    /// A symlink's target: `READLINK`.
    public enum Link {}
    /// `fuse_kstatfs`: `STATFS`.
    public enum Statistics {}
    /// `fuse_init_out`: `INIT`.
    public enum Initialized {}
}

extension FUSEPending where Answer == FUSEAnswer.Empty {
    public func reply() -> [UInt8] { FUSEWriter.message(unique) { _ in } }
}

extension FUSEPending where Answer == FUSEAnswer.Entry {
    public func reply(_ entry: FUSEEntry) -> [UInt8] {
        FUSEWriter.message(unique) { writer in
            writer.u64(entry.attributes.node)
            writer.u64(0)  // generation: a node is never reused
            writer.u64(entry.validSeconds)
            writer.u64(entry.validSeconds)
            writer.u32(0)
            writer.u32(0)
            entry.attributes.encode(into: &writer)
        }
    }
}

extension FUSEPending where Answer == FUSEAnswer.Attributes {
    public func reply(_ attributes: FUSEAttributes, validSeconds: UInt64) -> [UInt8] {
        FUSEWriter.message(unique) { writer in
            writer.u64(validSeconds)
            writer.u32(0)
            writer.u32(0)
            attributes.encode(into: &writer)
        }
    }
}

extension FUSEPending where Answer == FUSEAnswer.Opened {
    /// The handle, with `FOPEN_KEEP_CACHE` when `keepsCache`: what the kernel cached of the node stays valid.
    public func reply(handle: UInt64, keepsCache: Bool) -> [UInt8] {
        FUSEWriter.message(unique) { writer in
            writer.u64(handle)
            writer.u32(keepsCache ? 1 << 1 : 0)
            writer.u32(0)  // backing_id
        }
    }
}

extension FUSEPending where Answer == FUSEAnswer.Bytes {
    /// `bytes`, fewer than asked only at the file's end.
    public func reply(_ bytes: [UInt8]) -> [UInt8] {
        FUSEWriter.message(unique) { $0.bytes += bytes }
    }
}

extension FUSEPending where Answer == FUSEAnswer.Listing {
    /// `entries`, which fit the size the request asked for.
    public func reply(_ entries: [FUSEDirent]) -> [UInt8] {
        FUSEWriter.message(unique) { writer in
            for entry in entries { entry.encode(into: &writer) }
        }
    }
}

extension FUSEPending where Answer == FUSEAnswer.Link {
    public func reply(_ target: [UInt8]) -> [UInt8] {
        FUSEWriter.message(unique) { $0.bytes += target }
    }
}

extension FUSEPending where Answer == FUSEAnswer.Statistics {
    /// A volume of no blocks and no files, of 4,096-byte blocks and names up to 255 bytes.
    public func reply() -> [UInt8] {
        FUSEWriter.message(unique) { writer in
            writer.zeros(40)
            writer.u32(4096)  // bsize
            writer.u32(255)  // namelen
            writer.u32(4096)  // frsize
            writer.zeros(FUSELayout.statfsOut - 52)
        }
    }
}

extension FUSEPending where Answer == FUSEAnswer.Initialized {
    public func reply(_ reply: FUSEInitReply) -> [UInt8] {
        FUSEWriter.message(unique) { writer in
            writer.u32(FUSEInitNegotiation.major)
            writer.u32(reply.minor)
            writer.u32(reply.maxReadahead)
            writer.u32(reply.flags)
            writer.u16(0)  // max_background: the kernel's default
            writer.u16(0)  // congestion_threshold: the kernel's default
            writer.u32(4096)  // max_write: never written, and the kernel's floor
            writer.u32(1)  // time_gran: nanoseconds
            writer.u16(reply.maxPages)
            writer.zeros(FUSELayout.initOut - 30)
        }
    }
}

/// `FUSE_INIT`'s arguments the negotiation reads; `flags2` is not one, since nothing asked for is in it.
public struct FUSEInitRequest: Equatable, Sendable {
    public let major: UInt32
    public let minor: UInt32
    public let maxReadahead: UInt32
    public let flags: UInt32

    public init(major: UInt32, minor: UInt32, maxReadahead: UInt32, flags: UInt32) {
        self.major = major
        self.minor = minor
        self.maxReadahead = maxReadahead
        self.flags = flags
    }
}

/// What the filesystem answers `FUSE_INIT` with.
public struct FUSEInitReply: Equatable, Sendable {
    /// The minor both sides speak: the lower of the kernel's and ``FUSEInitNegotiation/newestMinor``.
    public let minor: UInt32
    public let maxReadahead: UInt32
    public let flags: UInt32
    public let maxPages: UInt16
}

/// A kernel whose protocol the filesystem does not speak.
public struct FUSEIncompatibleKernel: Error, Equatable, Sendable {
    public let major: UInt32
    public let minor: UInt32
}

/// `FUSE_INIT`'s negotiation (fuse.h, "Version negotiation"): major 7, the lower of the two minors.
public enum FUSEInitNegotiation {
    static let major: UInt32 = 7
    /// The first minor whose `fuse_init_out` is the 64 bytes this writes.
    public static let oldestMinor: UInt32 = 23
    /// The minor whose structures this writes: `fuse_open_out` grew past its 16 bytes at 7.47.
    public static let newestMinor: UInt32 = 46
    /// The pages a request carries at most.
    public static let maxPages: UInt16 = 64

    /// `FUSE_ASYNC_READ`, `FUSE_PARALLEL_DIROPS` and `FUSE_MAX_PAGES`: readahead in parallel, lookups in a directory
    /// in parallel, and `maxPages`.
    static let wanted: UInt32 = 1 << 0 | 1 << 18 | 1 << 22

    /// The reply to `request`: its minor capped at ``newestMinor``, its readahead, and of the flags it offers, the
    /// ones asked for; a kernel of another major, or a minor under ``oldestMinor``, is refused.
    public static func reply(to request: FUSEInitRequest) -> Result<FUSEInitReply, FUSEIncompatibleKernel> {
        guard request.major == major, request.minor >= oldestMinor else {
            return .failure(FUSEIncompatibleKernel(major: request.major, minor: request.minor))
        }
        return .success(
            FUSEInitReply(
                minor: min(request.minor, newestMinor), maxReadahead: request.maxReadahead,
                flags: request.flags & wanted, maxPages: maxPages))
    }
}

/// Reads little-endian integers at offsets into bytes.
struct FUSEReader {
    let bytes: [UInt8]

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var count: Int { bytes.count }

    func u16(_ offset: Int) -> UInt16 { UInt16(value(offset, 2)) }
    func u32(_ offset: Int) -> UInt32 { UInt32(value(offset, 4)) }
    func u64(_ offset: Int) -> UInt64 { value(offset, 8) }

    private func value(_ offset: Int, _ width: Int) -> UInt64 {
        (0..<width).reduce(0) { $0 | UInt64(bytes[offset + $1]) << (8 * $1) }
    }
}

/// Appends little-endian integers.
struct FUSEWriter {
    var bytes: [UInt8] = []

    mutating func u16(_ value: UInt16) { append(UInt64(value), 2) }
    mutating func u32(_ value: UInt32) { append(UInt64(value), 4) }
    mutating func u64(_ value: UInt64) { append(value, 8) }
    mutating func zeros(_ count: Int) { bytes += repeatElement(0, count: count) }

    private mutating func append(_ value: UInt64, _ width: Int) {
        for index in 0..<width { bytes.append(UInt8(truncatingIfNeeded: value >> (8 * index))) }
    }

    /// The reply to `unique`: `fuse_out_header`, its length counted from what `body` writes, then the body; with
    /// `error`, the header alone.
    static func message(_ unique: UInt64, error: FUSEErrno? = nil, _ body: (inout FUSEWriter) -> Void) -> [UInt8] {
        var payload = FUSEWriter()
        if error == nil { body(&payload) }
        var writer = FUSEWriter()
        writer.u32(UInt32(FUSELayout.outHeader + payload.bytes.count))
        writer.u32(UInt32(bitPattern: -(error?.rawValue ?? 0)))
        writer.u64(unique)
        writer.bytes += payload.bytes
        return writer.bytes
    }
}
#endif
