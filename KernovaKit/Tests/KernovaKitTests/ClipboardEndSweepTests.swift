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

    // Rated S1 + D3: what a paste landed in a guest, a copied file whole, stays on the guest's disk after nothing of
    // the Mac's copy is left on the guest's clipboard, for as long as the guest agent runs.
    @Test("Once nothing of an offer a guest pasted is on its clipboard, nothing its paste landed is in staging")
    func pastedEndings() async throws {
        try await ClipboardEndSweep<PasteboardPairedClipboard>(staging: staging.root).runPastedEndings()
    }
}
