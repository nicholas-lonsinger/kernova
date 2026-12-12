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
import KernovaPortableTestSupport
import KernovaWire
import Testing

@testable import KernovaTreeTransfer

/// A root file read as it lands, through the descriptor the receiver opens for it, on this machine's own volume.
@Suite("A root file read as it lands")
struct ArrivingRootTests {
    /// A volume's hole unit on every system these tests run on, which the runs below straddle.
    private static let block = 4_096

    @Test(
        "Every byte below the readable count reads as it landed, through runs of data and of zeros", arguments: 0..<60)
    func readableIsWhatLanded(_ seed: Int) throws {
        var random = SplitMix64(seed: UInt64(seed) &* 0x9E37_79B9)
        var container = RawContainer()
        var content = Data()
        // Runs of data, of zero bytes sent as data, and of zeros sent as zero-run records: whole blocks and parts.
        var runs: [(Data, asRecord: Bool)] = []
        for _ in 0..<(4 + Int(random.next() % 6)) {
            let count = [Self.block, 2 * Self.block, Self.block / 2, 3 * Self.block + 17, 1][Int(random.next() % 5)]
            switch random.next() % 3 {
            case 0: runs.append((random.bytes(count), false))
            case 1: runs.append((Data(count: count), false))
            default: runs.append((Data(count: count), true))
            }
        }
        for run in runs { content += run.0 }
        container.header(file(depth: 0, size: UInt64(content.count)))
        for run in runs {
            if run.asRecord { container.zeros(UInt64(run.0.count)) } else { container.chunk(run.0) }
        }
        container.end()

        let landing = try Landing(kernelContainment: false)
        let receiver = TreeReceiver(
            name: .exactly(bytes("r")), accepting: acceptance(.file), decodingWorkers: 0,
            fileSystem: landing.fileSystem,
            destination: try landing.openDestination(), destinationPathByteCount: landing.destinationPath.utf8.count,
            opensRoot: true)
        var reader: Int32?
        defer { if let reader { landing.fileSystem.close(reader) } }
        var start = container.data.startIndex
        while start < container.data.endIndex {
            let end = min(start + 1 + Int(random.next() % 9_000), container.data.endIndex)
            try receiver.receive(container.data[start..<end])
            start = end
            try check(receiver, content, &reader)
        }
        try receiver.finish()
        try check(receiver, content, &reader)
        #expect(receiver.rootReadable == UInt64(content.count))
    }

    /// Reads what `receiver` says is readable through the root file's own reader, taken once, and holds it to
    /// `content`.
    private func check(
        _ receiver: TreeReceiver<POSIXTreeFileSystem>, _ content: Data, _ reader: inout Int32?
    ) throws {
        if reader == nil { reader = receiver.takeRootReader() }
        guard let readable = receiver.rootReadable else { return }
        let descriptor = try #require(reader, "the root file is readable before its reader was handed over")
        var read = Data(count: Int(readable))
        let got = read.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, 0) }
        #expect(got == Int(readable), "read \(got) of the \(readable) bytes said to be readable")
        #expect(read.prefix(max(got, 0)) == content.prefix(max(got, 0)))
    }

    @Test("A root whose size is not the one it is held to is refused before its file is opened")
    func otherSizeIsRefused() throws {
        for declared: UInt64 in [4, 6] {
            let landing = try Landing(kernelContainment: false)
            let receiver = try arriving(landing, ContainerRootExpectation(size: 5, version: nil))
            let result = Result { () throws(TreeWriteFailure) in
                try receiver.receive(Self.fileContainer(size: declared, time: Self.time))
            }
            #expect(result.failure?.reason == .container(.rootSizeChanged(declared: declared, expected: 5)))
            #expect(result.failure?.wireError.code == .itemChanged)
            #expect(result.failure?.wireError.item.path == [Data("r".utf8)])
            #expect(receiver.takeRootReader() == nil)
        }
    }

    @Test("A root of the size it is held to is admitted whatever its time, and with a resource fork")
    func statedSizeIsAdmitted() throws {
        let landing = try Landing(kernelContainment: false)
        let receiver = try arriving(landing, ContainerRootExpectation(size: 5, version: nil))
        try receiver.receive(Self.fileContainer(size: 5, time: Self.time, resourceFork: 3))
        #expect(receiver.rootModificationTime == Self.time)
        let reader = try #require(receiver.takeRootReader())
        landing.fileSystem.close(reader)
    }

    @Test("A root held to a version is refused at another time and admitted at its own")
    func versionIsHeld() throws {
        var later = Self.time
        later.nanoseconds += 1
        for (time, admitted) in [(later, false), (Self.time, true)] {
            let landing = try Landing(kernelContainment: false)
            let receiver = try arriving(landing, ContainerRootExpectation(size: 5, version: Self.time))
            let result = Result { () throws(TreeWriteFailure) in
                try receiver.receive(Self.fileContainer(size: 5, time: time))
            }
            if admitted {
                #expect(result.failure == nil)
                if let reader = receiver.takeRootReader() { landing.fileSystem.close(reader) }
            } else {
                #expect(result.failure?.reason == .container(.rootVersionChanged))
                #expect(result.failure?.wireError.code == .itemChanged)
            }
        }
    }

    // MARK: - Support

    private static var time: Kernova_V2_Timespec {
        var time = Kernova_V2_Timespec()
        time.seconds = 1_765_000_000
        time.nanoseconds = 123_456_789
        return time
    }

    /// A FILE container whose root declares `size` bytes of data, modified at `time`, carrying `size` bytes and a
    /// resource fork of `resourceFork` bytes.
    private static func fileContainer(size: UInt64, time: Kernova_V2_Timespec, resourceFork: UInt64 = 0) -> Data {
        var header = withResourceFork(file(depth: 0, size: size), size: resourceFork)
        header.modificationTime = time
        var container = RawContainer()
        container.file(header, pattern(Int(size)))
        if resourceFork > 0 { container.chunk(pattern(Int(resourceFork), seed: 9)) }
        container.end()
        return container.data
    }

    /// A receiver landing a FILE in `landing`, its root held to `expected` and opened to read as it lands.
    private func arriving(_ landing: Landing, _ expected: ContainerRootExpectation) throws
        -> TreeReceiver<POSIXTreeFileSystem>
    {
        var accepted = acceptance(.file)
        accepted.expectedRoot = expected
        return TreeReceiver(
            name: .exactly(bytes("r")), accepting: accepted, decodingWorkers: 0, fileSystem: landing.fileSystem,
            destination: try landing.openDestination(), destinationPathByteCount: landing.destinationPath.utf8.count,
            opensRoot: true)
    }
}

#endif
