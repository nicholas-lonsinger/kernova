// On macOS, KernovaKitTests runs the sweep over the Mac's clipboard, which reaches every call site this run does.
#if os(Linux)
import Foundation
import KernovaPortableTestSupport
import KernovaStaging
import Testing

/// ``ClipboardEndSweep`` over a fake platform clipboard, which speaks only the seam.
@Suite("ClipboardEnd sweep")
@MainActor
struct ClipboardEndSweepTests {
    private let scratch: PortableScratchDirectory

    init() throws {
        scratch = try PortableScratchDirectory(prefix: "ClipboardEndSweepTests")
    }

    @Test(
        "Every sequence of copies, commands, requests, gate, link and console changes, deliveries, over-budget offers, polls, landings, answers and pastes keeps the rules"
    )
    func sweep() async throws {
        let staging = ProcessStagingRoot(parent: scratch.url.appendingPathComponent("staging", isDirectory: true))
        try await ClipboardEndSweep<FakePairedClipboard>(staging: staging).run()
    }

    // Rated S1 + D3: what a paste landed in a guest stays on the guest's disk after nothing of the Mac's copy is left
    // on the guest's clipboard, for as long as the guest agent runs.
    @Test("Once nothing of an offer a guest pasted is on its clipboard, nothing its paste landed is in staging")
    func pastedEndings() async throws {
        let staging = ProcessStagingRoot(parent: scratch.url.appendingPathComponent("staging", isDirectory: true))
        try await ClipboardEndSweep<FakePairedClipboard>(staging: staging).runPastedEndings()
    }
}
#endif
