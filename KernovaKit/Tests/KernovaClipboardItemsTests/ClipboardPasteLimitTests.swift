#if canImport(Darwin) || os(Linux)
import KernovaClipboardItems
import Testing

@Suite("ClipboardPasteLimit")
struct ClipboardPasteLimitTests {

    // MARK: - fromPolicy

    @Test("a policy value past Int's range clamps instead of trapping")
    func fromPolicyClampsAnOversizedValue() {
        #expect(ClipboardPasteLimit.fromPolicy(UInt64.max) == Int.max)
    }
}
#endif
