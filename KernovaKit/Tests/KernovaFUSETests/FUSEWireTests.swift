#if canImport(Darwin) || os(Linux)
import Testing

@testable import KernovaFUSE

@Suite("The FUSE wire")
struct FUSEWireTests {
    /// Every name length a listing can carry: `fuse_dirent` is 24 bytes, then the name, padded with zeros to a
    /// multiple of 8 (fuse.h: `FUSE_NAME_OFFSET`, `FUSE_DIRENT_ALIGN`, `FUSE_DIRENT_SIZE`).
    @Test("A listing entry of every name length is laid out and padded as fuse.h's FUSE_DIRENT_SIZE says")
    func direntOfEveryNameLength() {
        for length in 1...255 {
            let name = (0..<length).map { UInt8(0x61 + $0 % 26) }
            let entry = FUSEDirent(node: 0x0102_0304_0506_0708, cookie: 9, type: 8, name: name)
            let bytes = FUSEPending<FUSEAnswer.Listing>(77).reply([entry, entry])
            let padded = (24 + length + 7) / 8 * 8
            #expect(bytes.count == 16 + 2 * padded, "name length \(length)")
            #expect(Array(bytes[0..<4]) == le32(UInt32(16 + 2 * padded)), "name length \(length)")
            for start in [16, 16 + padded] {
                #expect(Array(bytes[start..<start + 8]) == [8, 7, 6, 5, 4, 3, 2, 1], "name length \(length)")
                #expect(Array(bytes[start + 16..<start + 20]) == le32(UInt32(length)), "name length \(length)")
                #expect(Array(bytes[start + 24..<start + 24 + length]) == name, "name length \(length)")
                #expect(bytes[start + 24 + length..<start + padded].allSatisfy { $0 == 0 }, "name length \(length)")
            }
        }
    }

    /// Hand-worked from fuse.h: a 5-byte name pads to 32 bytes, an 8-byte one is exactly 32, a 9-byte one 40.
    @Test("Listing entries match bytes worked by hand from fuse.h")
    func direntBytesByHand() {
        let entries = [
            FUSEDirent(node: 2, cookie: 1, type: 4, name: Array("a.txt".utf8)),
            FUSEDirent(node: 3, cookie: 2, type: 8, name: Array("12345678".utf8)),
            FUSEDirent(node: 4, cookie: 3, type: 10, name: Array("123456789".utf8)),
        ]
        let expected: [UInt8] =
            [120, 0, 0, 0, 0, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0]
            + [2, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 5, 0, 0, 0, 4, 0, 0, 0]
            + [0x61, 0x2E, 0x74, 0x78, 0x74, 0, 0, 0]
            + [3, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 8, 0, 0, 0, 8, 0, 0, 0]
            + Array("12345678".utf8)
            + [4, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 9, 0, 0, 0, 10, 0, 0, 0]
            + Array("123456789".utf8) + [0, 0, 0, 0, 0, 0, 0]
        #expect(FUSEPending<FUSEAnswer.Listing>(5).reply(entries) == expected)
    }

    /// fuse.h's version negotiation: the same major, the lower minor; a minor from 7.23, where `fuse_init_out`
    /// became 64 bytes; and of the flags offered, only `FUSE_ASYNC_READ`, `FUSE_PARALLEL_DIROPS` and
    /// `FUSE_MAX_PAGES` (bits 0, 18 and 22) asked for. `FUSE_INIT` arrives with the 16 bytes of its arguments
    /// before 7.36 and 64 after, both read the same.
    @Test("FUSE_INIT is answered as fuse.h's negotiation says for every kernel minor and every offer")
    func initNegotiation() {
        let others: [UInt32] = [0, 0x73ff_fffb & ~(1 | 1 << 18 | 1 << 22), 0xffff_ffff & ~(1 | 1 << 18 | 1 << 22)]
        for major: UInt32 in [6, 7, 8] {
            for minor: UInt32 in 0...60 {
                for wantedBits in 0..<8 {
                    let offeredWanted =
                        (wantedBits & 1 != 0 ? 1 : 0) | (wantedBits & 2 != 0 ? 1 << 18 : 0)
                        | (wantedBits & 4 != 0 ? 1 << 22 : 0)
                    for other in others {
                        let flags = UInt32(offeredWanted) | other
                        for bodyLength in [16, 64] {
                            var request = le32(40 + UInt32(bodyLength)) + le32(26) + le64(0x0102) + le64(0)
                            request += le32(1000) + le32(1000) + le32(4242) + le32(0)
                            request += le32(major) + le32(minor) + le32(131_072) + le32(flags)
                            request += [UInt8](repeating: 0xEE, count: bodyLength - 16)
                            guard let incoming = FUSEIncoming(request),
                                case .initialize(let initRequest) = incoming.request
                            else {
                                Issue.record("FUSE_INIT \(major).\(minor) of \(bodyLength) bytes did not decode")
                                continue
                            }
                            let answer = FUSEInitNegotiation.reply(to: initRequest)
                            guard major == 7, minor >= 23 else {
                                #expect(answer == .failure(FUSEIncompatibleKernel(major: major, minor: minor)))
                                continue
                            }
                            guard case .success(let reply) = answer else {
                                Issue.record("FUSE_INIT \(major).\(minor) was refused")
                                continue
                            }
                            let bytes = FUSEPending<FUSEAnswer.Initialized>(0x0102).reply(reply)
                            var expected = le32(80) + le32(0) + le64(0x0102)
                            expected += le32(7) + le32(min(minor, 46)) + le32(131_072) + le32(UInt32(offeredWanted))
                            expected += le16(0) + le16(0) + le32(4096) + le32(1) + le16(64)
                            expected += [UInt8](repeating: 0, count: 34)
                            #expect(bytes == expected, "FUSE_INIT \(major).\(minor) offering \(flags)")
                        }
                    }
                }
            }
        }
    }
}

#endif
