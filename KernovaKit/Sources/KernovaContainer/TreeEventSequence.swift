#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaWire

/// The rules a stream of `TreeEvent`s keeps, whichever format produced it and whoever consumes it: one root
/// entry of the type the pull names, carrying the item's name when the pull's storage is FILE_OR_FOLDER and
/// none otherwise; each entry at the depth of the directories entered, each directory left once; a file's
/// data, then — after `resourceFork` — its resource fork, each exactly the size its header declares, then
/// `finishFile`; every header held to `ValidatedEntry` and to what the pull accepts; and `end` last, once
/// everything is left.
///
/// The container grammar admits each record's events through one, so the encoder and decoder keep these
/// rules, and a tree writer admits every event through one before it acts, so any other producer keeps them
/// too. Each event is admitted before the next; after a refusal, discard it.
public struct TreeEventSequence: Sendable {
    /// Which part of a file its bytes are.
    public enum FilePart: Sendable, Equatable {
        case data
        case resourceFork
    }

    /// The file whose bytes are arriving.
    public struct OpenFile: Sendable {
        /// Its header.
        public let entry: ValidatedEntry
        /// The part its bytes now count against.
        public fileprivate(set) var part: FilePart = .data
        /// The bytes that part still owes.
        public fileprivate(set) var remaining: UInt64

        /// The bytes still owed, the resource fork's included while the data's are arriving.
        public var owed: UInt64 {
            guard part == .data else { return remaining }
            let (sum, overflow) = remaining.addingReportingOverflow(entry.resourceForkByteCount)
            return overflow ? .max : sum
        }

        /// Whether the data has all its bytes and the resource fork's are next.
        public var resourceForkFollows: Bool {
            part == .data && remaining == 0 && entry.resourceForkByteCount > 0
        }

        /// Whether every byte has arrived, so `finishFile` is next.
        public var isWhole: Bool { owed == 0 }
    }

    /// What an admitted event asks of its consumer.
    public enum Admitted: Sendable {
        /// An entry's header, keeping every rule.
        case entry(ValidatedEntry)
        /// Bytes of the open file's `part`, after those already admitted.
        case content(FilePart)
        /// A step that carries nothing to land: a leave, the start of a resource fork, a file's finish, the end.
        case step
    }

    /// What the pull accepts.
    public let acceptance: ContainerAcceptance
    /// The directories entered and not yet left.
    public private(set) var enteredDirectories = 0
    /// The file whose bytes are arriving, from its `beginFile` to its `finishFile`.
    public private(set) var openFile: OpenFile?
    /// The entries admitted, and the bytes their files carried.
    public private(set) var counts = ContainerError.Counts(entries: 0, bytes: 0)
    /// The bytes the entries admitted declare their chunks carry, data and resource fork: what `counts.bytes`
    /// reaches once each has all its bytes.
    public private(set) var declaredBytes: UInt64 = 0
    /// What the root entry declares, once it is admitted.
    public private(set) var root: TreeRoot?
    /// Whether `end` was admitted.
    public private(set) var isEnded = false
    /// The logical bytes the entries so far land, which the byte ceiling bounds.
    private var landedBytes: UInt64 = 0

    /// A sequence held to what `acceptance` admits.
    ///
    /// - Parameter acceptance: What the pull accepts.
    public init(accepting acceptance: ContainerAcceptance) {
        self.acceptance = acceptance
    }

    /// Admits `event`, the next of the stream.
    ///
    /// - Parameter event: The event.
    /// - Returns: What it asks of its consumer.
    /// - Throws: `ContainerError` naming the rule it breaks.
    @discardableResult
    public mutating func admit(_ event: TreeEvent) throws(ContainerError) -> Admitted {
        guard !isEnded else { throw .bytesAfterEnd }
        switch event {
        case .enterDirectory(let header), .beginFile(let header), .symlink(let header):
            return .entry(try admitEntry(header, as: event))
        case .bytes(let bytes):
            return try admitContent(UInt64(bytes.count))
        case .zeros(let count):
            return try admitContent(count)
        case .resourceFork:
            guard var file = openFile, file.part == .data else { throw .eventOutOfOrder }
            guard file.remaining == 0 else { throw .entryIncomplete(remaining: file.remaining) }
            guard file.entry.resourceForkByteCount > 0 else { throw .resourceForkUndeclared }
            file.part = .resourceFork
            file.remaining = file.entry.resourceForkByteCount
            openFile = file
        case .finishFile:
            guard let file = openFile else { throw .eventOutOfOrder }
            guard file.isWhole else { throw .entryIncomplete(remaining: file.owed) }
            openFile = nil
        case .leaveDirectory:
            if let openFile { throw .entryIncomplete(remaining: openFile.owed) }
            guard enteredDirectories > 0 else { throw .eventOutOfOrder }
            enteredDirectories -= 1
        case .end:
            if let openFile { throw .entryIncomplete(remaining: openFile.owed) }
            guard counts.entries > 0 else { throw .noEntry }
            guard enteredDirectories == 0 else { throw .eventOutOfOrder }
            isEnded = true
        }
        return .step
    }

    /// Admits `count` bytes of the open file's current part.
    ///
    /// - Parameter count: The bytes, as a chunk or event carries them.
    /// - Returns: The part they belong to.
    /// - Throws: `ContainerError` naming the rule they break.
    public mutating func admitContent(_ count: UInt64) throws(ContainerError) -> Admitted {
        guard !isEnded else { throw .bytesAfterEnd }
        guard var file = openFile else { throw .chunkOutsideEntry }
        guard count > 0 else { throw .emptyChunk }
        guard count <= file.remaining else { throw .chunkPastEntrySize(count: count, remaining: file.remaining) }
        file.remaining -= count
        openFile = file
        counts.bytes += count
        return .content(file.part)
    }

    private mutating func admitEntry(_ header: EntryHeader, as event: TreeEvent) throws(ContainerError)
        -> ValidatedEntry
    {
        if let openFile { throw .entryIncomplete(remaining: openFile.owed) }
        try place(header, as: event)
        let entry = try ValidatedEntry(header)
        if entry.isLZ4 && !acceptance.acceptsLZ4 { throw .lz4NotAccepted }
        landedBytes = try acceptance.admitLanding(entry, after: landedBytes)
        // An entry carries no more than it lands, so the sum stays within the landed bytes just bounded.
        declaredBytes += entry.carriedByteCount
        if counts.entries == 0 {
            root = TreeRoot(name: header.name, declaresWhole: header.type == .file || header.type == .data)
        }
        counts.entries += 1
        switch header.type {
        case .directory: enteredDirectories += 1
        case .symlink: break
        default: openFile = OpenFile(entry: entry, remaining: entry.dataByteCount)
        }
        return entry
    }

    /// Checks that `header` is the entry `event` creates and lies where the stream is: the root first, of the
    /// pull's type and named as its storage says, and every other entry inside the directories entered, at their
    /// depth.
    private func place(_ header: EntryHeader, as event: TreeEvent) throws(ContainerError) {
        let matches: Bool
        switch (header.type, event) {
        case (.unspecified, _), (.UNRECOGNIZED, _): throw .unknownEntryType
        case (.directory, .enterDirectory), (.symlink, .symlink), (.file, .beginFile), (.data, .beginFile):
            matches = true
        default: matches = false
        }
        guard matches else { throw .eventTypeMismatch(header.type) }
        if counts.entries == 0 {
            guard header.depth == 0 else { throw .firstEntryNotAtRoot(depth: header.depth) }
            guard Self.rootType(header.type, fits: acceptance.storage) else {
                throw .rootTypeMismatch(header.type, expected: acceptance.storage)
            }
            if acceptance.storage == .fileOrFolder {
                guard !header.name.isEmpty else { throw .invalidName }
            } else {
                guard header.name.isEmpty else { throw .rootEntryNamed }
            }
            return
        }
        guard header.type != .data else { throw .dataEntryNotRoot }
        guard header.depth > 0 else { throw .secondRootEntry }
        guard Int(header.depth) <= enteredDirectories else {
            throw .depthBeyondParent(depth: header.depth, enteredDirectories: enteredDirectories)
        }
        guard Int(header.depth) == enteredDirectories else {
            throw .directoryNotLeft(depth: header.depth, enteredDirectories: enteredDirectories)
        }
    }

    /// Whether a root entry of `type` is one a representation of `storage` sends.
    static func rootType(_ type: EntryHeader.TypeEnum, fits storage: Representation.Storage) -> Bool {
        switch storage {
        case .inline: type == .data
        case .file: type == .file
        case .folder: type == .directory
        case .fileOrFolder: type == .file || type == .directory
        case .unspecified, .UNRECOGNIZED: false
        }
    }
}

/// What a stream's root entry declares of its item: the name it carries — a FILE_OR_FOLDER's own, empty for every
/// other storage — and whether the bytes it declares are all the item carries, as a file's or a DATA entry's are, and
/// a directory's, whose entries declare theirs as they come, are not.
public struct TreeRoot: Sendable, Equatable {
    public let name: Data
    public let declaresWhole: Bool
}
