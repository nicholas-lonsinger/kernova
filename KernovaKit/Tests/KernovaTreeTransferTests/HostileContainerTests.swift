#if canImport(Darwin) || os(Linux)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import KernovaContainer
import KernovaFileTree
import KernovaWire
import Testing

@testable import KernovaTreeTransfer

/// Hostile containers fed through the decoder into the writer, with the kernel's containment off — the
/// property macOS 12 to 15.3 rests on — and on. Every case ends with nothing outside the destination and
/// the destination empty, and the failure names where it happened. Nothing asserted rests on a permission
/// check, so the suite means the same run as root, as the Linux CI container runs it.
@Suite("Hostile containers")
struct HostileContainerTests {
    /// A folder `r` holding `child`, its bytes, and the end.
    private static func folder(holding child: EntryHeader, content: Data = Data()) -> Data {
        var container = RawContainer()
        container.header(directory(depth: 0))
        container.file(child, content)
        container.end()
        return container.data
    }

    static let invalidNames: [[UInt8]] = [
        bytes(".."), bytes("."), bytes("/etc"), [], bytes("a/b"), [0x61, 0x00, 0x62], bytes("../outside"),
    ]

    @Test(
        "a name that is `..`, `.`, absolute, empty, or holds `/` or NUL is refused, below the root and as the item's",
        arguments: bothLayers, invalidNames)
    func invalidNamesAreRefused(kernelContainment: Bool, name: [UInt8]) throws {
        let landing = try Landing(kernelContainment: kernelContainment)
        let below = try landing.land(Self.folder(holding: file(name, depth: 1, size: 0))).failure
        #expect(below == TreeWriteFailure(path: [bytes("r")], reason: .container(.invalidName)))
        try landing.expectNothingOutside()

        var root = RawContainer()
        root.header(directory(depth: 0))
        root.end()
        let atRoot = try landing.land(root.data, as: name).failure
        #expect(atRoot == TreeWriteFailure(path: [name], reason: .container(.invalidName)))
        try landing.expectNothingOutside()
    }

    /// A pull whose root entry carries `name`, of `storage`, and what refuses it: a FILE_OR_FOLDER's root must
    /// carry one path component, and any other storage's none.
    struct RootName: Sendable, CustomTestStringConvertible {
        let storage: Representation.Storage
        let isDirectory: Bool
        let name: [UInt8]
        let refusal: ContainerError

        var testDescription: String {
            "\(storage) \(isDirectory ? "directory" : "file") root named \(name.count) bytes \(name.prefix(8))"
        }

        /// `name`, which no FILE_OR_FOLDER root may carry, on each kind of root.
        static func invalid(_ name: [UInt8]) -> [Self] {
            [true, false].map {
                Self(storage: .fileOrFolder, isDirectory: $0, name: name, refusal: .invalidName)
            }
        }

        /// The protocol carries one component of 1 to 255 bytes, its limit and not a file system's, never `.`, `..`,
        /// `/` or NUL; 256 bytes is one too many.
        static let all: [Self] =
            [[], bytes("."), bytes(".."), bytes("a/b"), [0x61, 0x00, 0x62], [UInt8](repeating: 0x61, count: 256)]
            .flatMap { invalid($0) }
            + [Representation.Storage.file, .folder].map {
                Self(storage: $0, isDirectory: $0 == .folder, name: bytes("named"), refusal: .rootEntryNamed)
            }
    }

    @Test(
        "a root entry's name is one path component for a FILE_OR_FOLDER and none for any other storage: nothing lands",
        arguments: bothLayers, RootName.all)
    func rootEntryNameIsHeldToItsStorage(kernelContainment: Bool, root: RootName) throws {
        let landing = try Landing(kernelContainment: kernelContainment)
        var container = RawContainer()
        container.header(
            root.isDirectory
                ? directory(root.name, depth: 0) : file(root.name, depth: 0, size: 0))
        container.end()
        let failure = try landing.land(
            container.data, publishing: root.storage == .fileOrFolder ? .carriedByRoot : .exactly(bytes("r")),
            accepting: acceptance(root.storage)
        ).failure
        #expect(failure?.reason == .container(root.refusal))
        try landing.expectNothingOutside()
    }

    /// The two entries of each duplicate shape, the second taking the first's name.
    enum Shape: String, CaseIterable, Sendable {
        case smallFileThenSmallFile, largeFileThenLargeFile, smallFileThenLargeFile, directoryThenDirectory
        case fileThenDirectory, directoryThenFile, symlinkThenDirectory, symlinkThenFile, fileThenSymlink
        case symlinkThenSymlink

        func append(to container: inout RawContainer, name: String) {
            func small() { container.file(file(name, depth: 1, size: 3), Data("abc".utf8)) }
            func large() { container.file(file(name, depth: 1, size: largeFileSize), pattern(Int(largeFileSize))) }
            func folder() {
                container.header(directory(name, depth: 1))
                container.file(file("inner", depth: 2, size: 1), Data("i".utf8))
            }
            func link() { container.header(symlinkEntry(name, depth: 1, target: "elsewhere")) }
            switch self {
            case .smallFileThenSmallFile: small(); small()
            case .largeFileThenLargeFile: large(); large()
            case .smallFileThenLargeFile: small(); large()
            case .directoryThenDirectory: folder(); folder()
            case .fileThenDirectory: small(); folder()
            case .directoryThenFile: folder(); small()
            case .symlinkThenDirectory: link(); folder()
            case .symlinkThenFile: link(); small()
            case .fileThenSymlink: small(); link()
            case .symlinkThenSymlink: link(); link()
            }
        }
    }

    @Test("a name taken twice fails at the second creation with EEXIST", arguments: bothLayers, Shape.allCases)
    func duplicatesFailAtCreation(kernelContainment: Bool, shape: Shape) throws {
        let landing = try Landing(kernelContainment: kernelContainment)
        var container = RawContainer()
        container.header(directory(depth: 0))
        container.file(file("before", depth: 1, size: 1), Data("b".utf8))
        shape.append(to: &container, name: "twice")
        container.file(file("after", depth: 1, size: 1), Data("a".utf8))
        container.end()
        let failure = try #require(try landing.land(container.data).failure)
        #expect(failure == TreeWriteFailure(path: [bytes("r"), bytes("twice")], reason: .system(.init(code: EEXIST))))
        try landing.expectNothingOutside()
    }

    @Test("a header, chunk or LZ4 chunk over its record ceiling is refused from its prefix", arguments: bothLayers)
    func oversizeRecordsAreRefused(kernelContainment: Bool) throws {
        let landing = try Landing(kernelContainment: kernelContainment)
        for (kind, length) in [
            (ContainerRecordKind.header, ContainerRecord.maxHeaderPayload + 1),
            (.chunk, ContainerRecord.maxChunkPayload + 1),
        ] {
            var container = RawContainer()
            container.header(directory(depth: 0))
            container.header(file("f", depth: 1, size: 1 << 21))
            var prefix = Data([kind.rawValue])
            prefix.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: length >> ($0 * 8)) })
            let failure = try landing.land(container.data + prefix).failure
            #expect(
                failure
                    == TreeWriteFailure(
                        path: [bytes("r"), bytes("f")],
                        reason: .container(.recordLengthOutOfRange(kind: kind, length: length))))
            try landing.expectNothingOutside()
        }

        var lz4 = RawContainer()
        lz4.header(directory(depth: 0))
        var header = file("f", depth: 1, size: 1 << 21)
        header.lz4.size = 1 << 21
        lz4.header(header)
        let declared = ContainerRecord.maxChunkPayload + 1
        lz4.record(.lz4Chunk, Data((0..<4).map { UInt8(truncatingIfNeeded: declared >> ($0 * 8)) }) + Data([0]))
        let failure = try landing.land(lz4.data).failure
        #expect(
            failure
                == TreeWriteFailure(
                    path: [bytes("r"), bytes("f")],
                    reason: .container(.lz4SizeOutOfRange(declared: declared))))
        try landing.expectNothingOutside()
    }

    @Test(
        "sizes past the byte ceiling, alone or together, and chunks past their entry are refused", arguments: bothLayers
    )
    func oversizeSizesAreRefused(kernelContainment: Bool) throws {
        let landing = try Landing(kernelContainment: kernelContainment)
        var alone = RawContainer()
        alone.header(directory(depth: 0))
        alone.header(file("big", depth: 1, size: 1001))
        #expect(
            try landing.land(alone.data, accepting: acceptance(ceiling: 1000)).failure
                == TreeWriteFailure(
                    path: [bytes("r")], reason: .container(.exceedsByteCeiling(declared: 1001, ceiling: 1000))))
        try landing.expectNothingOutside()

        var together = RawContainer()
        together.header(directory(depth: 0))
        together.file(file("a", depth: 1, size: 600), pattern(600))
        together.header(file("b", depth: 1, size: 401))
        #expect(
            try landing.land(together.data, accepting: acceptance(ceiling: 1000)).failure
                == TreeWriteFailure(
                    path: [bytes("r")], reason: .container(.exceedsByteCeiling(declared: 1001, ceiling: 1000))))
        try landing.expectNothingOutside()

        var forked = RawContainer()
        forked.header(directory(depth: 0))
        forked.header(withResourceFork(file("f", depth: 1, size: 600), size: 401))
        #expect(
            try landing.land(forked.data, accepting: acceptance(ceiling: 1000)).failure
                == TreeWriteFailure(
                    path: [bytes("r")], reason: .container(.exceedsByteCeiling(declared: 1001, ceiling: 1000))))
        try landing.expectNothingOutside()

        var past = RawContainer()
        past.header(directory(depth: 0))
        past.header(file("f", depth: 1, size: 2))
        past.chunk(Data("abc".utf8))
        #expect(
            try landing.land(past.data).failure
                == TreeWriteFailure(
                    path: [bytes("r"), bytes("f")], reason: .container(.chunkPastEntrySize(count: 3, remaining: 2))))
        try landing.expectNothingOutside()
    }

    /// A container of every record kind: a folder, a nested folder, small and large files, a zero run, files
    /// with resource forks, and a symlink.
    private static func everyKind() -> RawContainer {
        var container = RawContainer()
        container.header(directory(depth: 0))
        container.header(directory("nested", depth: 1))
        container.file(file("small", depth: 2, size: 5), Data("small".utf8))
        container.header(file("large", depth: 2, size: largeFileSize + 4096))
        container.chunk(pattern(Int(largeFileSize)))
        container.zeros(4096)
        container.header(withResourceFork(file("forked", depth: 2, size: 3), size: 5))
        container.chunk(Data("abc".utf8))
        container.chunk(Data("forks".utf8))
        container.header(withResourceFork(file("Icon\r", depth: 2, size: 0), size: largeFileSize))
        container.chunk(pattern(Int(largeFileSize)))
        container.header(symlinkEntry("link", depth: 1, target: "nested/small"))
        container.end()
        return container
    }

    @Test("a container cut at any record boundary lands nothing", arguments: bothLayers)
    func truncationLandsNothing(kernelContainment: Bool) throws {
        let landing = try Landing(kernelContainment: kernelContainment)
        let container = Self.everyKind()
        for boundary in container.boundaries.dropLast() {
            let failure = try landing.land(container.data.prefix(boundary)).failure
            #expect(failure?.reason == .container(.truncated), "cut at \(boundary)")
            try landing.expectNothingOutside()
        }
        let landed = try landing.land(container.data, pieceSize: 7).get()
        #expect(
            try landing.landedEntries(landed)
                == [
                    "./link: symlink -> nested/small", "./nested/large: regular \(largeFileSize + 4096)",
                    "./nested/small: regular 5", "./nested/forked: regular 3", "./nested/Icon%d: regular 0",
                    ".: directory", "./nested: directory",
                ].sorted())
    }
}
#endif
