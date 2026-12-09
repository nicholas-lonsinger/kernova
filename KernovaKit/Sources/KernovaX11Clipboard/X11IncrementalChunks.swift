#if canImport(Darwin) || os(Linux)
/// How an answer of ``total`` bytes, more than one request carries, is cut for `INCR` (ICCCM §2.7.2): chunks of
/// ``chunkBytes``, the remainder folded into the last, so every chunk, the last included, holds from ``chunkBytes``
/// to twice that less one.
///
/// No chunk is 262,144 bytes or less: Mutter 51.1 with GLib 2.90 can then leave the paste of an X11 owner's `INCR`
/// answer without its end — observed every time every chunk was that small, and some of the time only the last was
/// (mutter#5158; Fedora 45, #2280). Kernova carries this rule for it.
public struct X11IncrementalChunks: Hashable, Sendable {
    /// Each chunk's size but the last's.
    public static let chunkBytes = 1 << 20

    /// The bytes cut.
    public let total: Int

    /// The cut of `total` bytes, at least ``chunkBytes``.
    public init(total: Int) {
        precondition(total >= Self.chunkBytes, "an INCR answer of \(total) bytes, under one chunk")
        self.total = total
    }

    /// How many chunks there are.
    public var count: Int { total / Self.chunkBytes }

    /// The offsets chunk `index` holds.
    public func range(_ index: Int) -> Range<Int> {
        let start = index * Self.chunkBytes
        return start..<(index == count - 1 ? total : start + Self.chunkBytes)
    }
}
#endif
