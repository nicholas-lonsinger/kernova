import AppKit
import Foundation
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaClipboardItems
import KernovaTestSupport
import KernovaWire
import Testing

@testable import KernovaPasteboard

/// The guest's clipboard over the session peer's CLIPBOARD items: when its copies are offered to the host, what
/// becomes of the host's offers, and what the menu shows of the connection — over a fake pasteboard only the test
/// polls and a link recording what it is asked to send.
@Suite("GuestClipboard", .caseScoped)
@MainActor
struct GuestClipboardTests {
    private let staging = TestStagingRoot()

    private struct Rig {
        let pasteboard: FakePasteboard
        let clipboard: GuestClipboard
    }

    private func rig() -> Rig {
        let pasteboard = FakePasteboard(pollsOnlyWhenTold: true)
        return Rig(pasteboard: pasteboard, clipboard: GuestClipboard(pasteboard: pasteboard, stagingRoot: staging.root))
    }

    /// The host's policy, passthrough `on` or off, its paste ceiling `maxPasteBytes` (0: the default).
    private static func policy(passthrough on: Bool, maxPasteBytes: Int = 0) -> PolicySnapshot {
        PolicySnapshot([
            ClipboardPolicyValue(maxPasteBytes: UInt64(maxPasteBytes), passthrough: on).policy(enabled: true)
        ])
    }

    /// Opens the gate on `link`: on the console, passthrough on, the connection usable.
    private func openGate(_ rig: Rig, _ link: RecordingLink) async throws {
        rig.clipboard.peer.setOnConsole(true)
        rig.clipboard.peer.apply(Self.policy(passthrough: true))
        rig.clipboard.peer.end.linkChanged(link)
        try await drainMainQueue()
    }

    /// A tick of the pasteboard's watch.
    private func poll(_ rig: Rig) {
        ClipboardPasteboardWatch.pollForTesting(rig.pasteboard)
    }

    private static func token(_ byte: UInt8) -> Data { Data(repeating: byte, count: 16) }
    private static let hostToken = token(9)

    private static func textItem() -> OfferedItem {
        var item = OfferedItem()
        var representation = Representation()
        representation.type = TypeDescriptor(appleUTI: NSPasteboard.PasteboardType.string.rawValue)
        representation.storage = .inline
        item.representations = [representation]
        return item
    }

    /// Has the host offer one item on `link` as `token` and waits for the guest pasteboard to be written.
    private func receiveHostOffer(_ rig: Rig, _ link: RecordingLink, token: Data = hostToken) async throws {
        let before = rig.pasteboard.changeCount
        rig.clipboard.peer.end.deliver(
            .offerReceived(ItemSetHeaderValue(feature: .clipboard, token: token, concealed: false, count: 1)),
            on: link)
        try await rig.pasteboard.changed.wait { rig.pasteboard.changeCount != before }
    }

    // MARK: - Gating

    @Test("The status reads disabled until a connection carries the clipboard, enabled while one does, disabled after")
    func statusFollowsTheConnection() async throws {
        let rig = rig()
        #expect(rig.clipboard.activity == .disabled)
        rig.clipboard.peer.end.linkChanged(RecordingLink())
        try await drainMainQueue()
        #expect(rig.clipboard.activity == .enabled)
        rig.clipboard.peer.end.linkChanged(nil)
        try await drainMainQueue()
        #expect(rig.clipboard.activity == .disabled)
    }

    // MARK: - The host's offers

    @Test("The host's policy sets each pull's byte ceiling, and a policy arriving later changes it for later offers")
    func policySetsThePullCeiling() async throws {
        let rig = rig()
        let link = RecordingLink(items: [Self.textItem()])
        rig.clipboard.peer.end.linkChanged(link)
        let first = ClipboardPasteLimit.choices[0]
        rig.clipboard.peer.apply(Self.policy(passthrough: false, maxPasteBytes: first))
        try await receiveHostOffer(rig, link)
        let pasteboard = rig.pasteboard
        let type = NSPasteboard.PasteboardType.string

        // A paste holds its thread until the pull ends, so it fires off the main actor.
        _ = try await offCooperativePool { pasteboard.invokeProvider(forType: type) }
        #expect(link.ceilings == [UInt64(first)])

        // The first offer's text landed, and serves again without a pull: a new offer's pull shows the ceiling.
        let raised = 16 * 1024 * 1024 * 1024
        rig.clipboard.peer.apply(Self.policy(passthrough: false, maxPasteBytes: raised))
        try await receiveHostOffer(rig, link, token: Self.token(8))
        _ = try await offCooperativePool { pasteboard.invokeProvider(forType: type) }
        #expect(link.ceilings == [UInt64(first), UInt64(raised)])
    }
}
