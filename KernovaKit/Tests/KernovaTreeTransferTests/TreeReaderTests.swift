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

/// What the reader refuses to put in a container, naming the entry.
@Suite("Tree reader")
struct TreeReaderTests {
    @Test("a file cut short while it is read fails as changed, and the reader then only repeats the failure")
    func truncatedWhileRead() throws {
        let bench = try FidelityBench()
        let name = bytes("growing")
        try bench.makeFile([name], randomBytes(1 << 20, seed: 1))
        let reader = try TreeReader(
            fileSystem: bench.fileSystem, root: bench.path([name]),
            accepting: ContainerAcceptance(storage: .file, byteCeiling: 1 << 30, decmpfsTypes: [], acceptsLZ4: false))
        _ = try reader.next()
        _ = try reader.next()
        try #require(withPath(bench.path([name])) { truncate($0, 1000) } == 0)
        let expected = TreeReadFailure(path: [name], reason: .changed)
        #expect(throws: expected) { while try reader.next() != nil {} }
        #expect(throws: expected) { try reader.next() }
    }

    #if canImport(Darwin)
    /// APFS holds a name of 304 bytes (100 three-byte characters and `.txt`); the protocol carries no more than 255.
    @Test("an item whose own name is longer than the protocol carries is read under the name it is carried by")
    func itemNamedPastTheProtocolLimitIsRead() throws {
        let bench = try FidelityBench()
        let name = bytes(String(repeating: "\u{4E2D}", count: 100) + ".txt")
        try bench.makeFile([name], Data("x".utf8))
        let reader = try TreeReader(
            fileSystem: bench.fileSystem, root: bench.path([name]),
            accepting: ContainerAcceptance(
                storage: .fileOrFolder, byteCeiling: 1 << 30, decmpfsTypes: [], acceptsLZ4: false),
            naming: .item(named: "Untitled.txt", untitledExtension: nil))
        guard case .beginFile(let header)? = try reader.next() else {
            Issue.record("expected the file's entry")
            return
        }
        #expect(header.name == Data(bytes("Untitled.txt")))
    }
    #endif
}
#endif
