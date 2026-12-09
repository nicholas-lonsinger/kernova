#if canImport(Darwin) || os(Linux)
import KernovaX11Clipboard
import Testing

/// How ``X11IncrementalChunks`` cuts every size an `INCR` answer can have on Xwayland, checked against what binds it
/// from outside: ICCCM §2.5, "the size should be less than the maximum-request-size", and mutter#5158, under which
/// Mutter 51.1 with GLib 2.90 can leave a paste without its end when one of its chunks, the last included, is 262,144
/// bytes or less (#2280, observed on Fedora 45).
@Suite("X11 INCR chunks")
struct X11IncrementalChunksTests {
    /// Xwayland's maximum request after `BigReqEnable`, less a `ChangeProperty`'s 28 bytes beside its data: the most
    /// one property answers with, past which an answer goes by `INCR` (research note 2026-12-06: 16,777,212).
    static let answerLimit = 16_777_212 - 28
    /// The largest chunk Mutter 51.1 can strand a paste on.
    static let strandingChunk = 262_144

    @Test("Every tail from one byte over a property through a mebibyte more is safe and closes chunks that cover it")
    func sweepsEveryTail() {
        for total in Self.answerLimit + 1...Self.answerLimit + X11IncrementalChunks.chunkBytes {
            let chunks = X11IncrementalChunks(total: total)
            // Every chunk of one size in 4,099, and the first and last two of the rest.
            Self.check(
                total, chunks,
                total % 4_099 == 0 ? Array(0..<chunks.count) : [0, chunks.count - 2, chunks.count - 1])
        }
    }

    @Test("The first and last chunks of sizes either side of every mebibyte up to 16 GiB are safe and meet the rest")
    func sweepsEveryMebibyte() {
        for mebibytes in 16...16 << 10 {
            for total in [mebibytes << 20 - 1, mebibytes << 20, mebibytes << 20 + 1] where total > Self.answerLimit {
                let chunks = X11IncrementalChunks(total: total)
                Self.check(total, chunks, [0, chunks.count - 2, chunks.count - 1])
            }
        }
    }

    /// The chunks of `total` at `indices`, ascending from the first to the last: they start at its first byte and end
    /// at its last, each over Mutter's stranding size and within one request, and each starts where the one before
    /// ends — where indices skip, at the offset the first chunk's size gives every chunk between.
    private static func check(_ total: Int, _ chunks: X11IncrementalChunks, _ indices: [Int]) {
        let ranges = indices.map(chunks.range)
        guard indices.first == 0, indices.last == chunks.count - 1, ranges.first?.lowerBound == 0,
            ranges.last?.upperBound == total,
            zip(zip(indices, ranges), zip(indices, ranges).dropFirst()).allSatisfy({ before, after in
                after.1.lowerBound
                    == (after.0 == before.0 + 1 ? before.1.upperBound : after.0 * (ranges.first?.count ?? 0))
            })
        else {
            Issue.record("\(total) bytes: chunks \(ranges) do not cover them in order")
            return
        }
        for chunk in ranges where chunk.count <= strandingChunk || chunk.count > answerLimit {
            Issue.record("\(total) bytes: a chunk of \(chunk.count)")
        }
    }
}
#endif
