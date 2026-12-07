import KernovaTestSupport
import Testing

/// ``ClipboardEndSweep`` over the Mac's clipboard: the real `NSPasteboardClipboard` over fake pasteboards, reaching
/// every call site of the end and the exchange the sweep over a fake platform clipboard does, and the adapter's own.
@Suite("ClipboardEnd sweep", .caseScoped)
@MainActor
struct ClipboardEndSweepTests {
    private let staging = TestStagingRoot()

    @Test(
        "Every sequence of copies, commands, requests, gate, link and console changes, deliveries, over-budget offers, polls, landings, answers and pastes keeps the rules"
    )
    func sweep() async throws {
        try await ClipboardEndSweep<PasteboardPairedClipboard>(staging: staging.root).run()
    }
}
