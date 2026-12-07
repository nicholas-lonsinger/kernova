import AppKit
import Foundation
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaClipboardItems
import KernovaItemTransfer
import KernovaKit
import KernovaLogging
import KernovaStaging
import KernovaSynchronization
import KernovaWire

/// The guest's clipboard over the session peer's CLIPBOARD items: its ``ClipboardEnd`` fed the host's policy, the
/// session's hold on the console and the connection, and what the end does shown as ``activity``. The end reports
/// its refusals and its pastes' readouts on the agent's transfer reporter.
@MainActor
final class GuestClipboard {
    /// The logger a clipboard logs through unless it is built with another.
    nonisolated static let defaultLogger = KernovaLogger(
        subsystem: "app.kernova.macosagent", category: "GuestClipboard")

    private let logger: KernovaLogger

    /// The guest's whole clipboard mechanism.
    let end: ClipboardEnd<ClipboardGuest>

    /// The paste ceiling the host's policy sets: what the end's publishes and pulls read, from any thread.
    private let pasteCeiling: Locked<Int>

    /// The latest clipboard activity, for the menu-bar status line.
    private(set) var activity: ClipboardActivity = .disabled

    /// A clipboard over `pasteboard`, landing the host's representations and calling in copied promises under
    /// `stagingRoot`, reporting as `reports` says and logging through `logger`. A paste lands no more than
    /// `pasteCeiling` bytes, and a copy is offered only at the host's request, until the host's policy says
    /// otherwise.
    init(
        pasteboard: any ClipboardPasteboard, stagingRoot: ProcessStagingRoot, reports: ClipboardEndReports,
        pasteCeiling: Int = ClipboardPasteLimit.defaultBytes, logger: KernovaLogger = GuestClipboard.defaultLogger
    ) {
        self.logger = logger
        let ceiling = Locked(pasteCeiling)
        self.pasteCeiling = ceiling
        // Its own provider registry: the providers it holds are the guest pasteboard's alone.
        end = ClipboardEnd(
            pasteboard: pasteboard, gate: .onCommand, stagingLabel: "agent", stagingRoot: stagingRoot,
            pasteCeiling: { ceiling.withLock { $0 } }, reports: reports,
            providerRegistry: LazyClipboardProviderRegistry(), logger: logger)
        end.onEvent = { [weak self] in self?.heard($0) }
    }

    /// The general pasteboard's clipboard.
    convenience init(stagingRoot: ProcessStagingRoot, reports: ClipboardEndReports) {
        self.init(pasteboard: NSPasteboard.general, stagingRoot: stagingRoot, reports: reports)
    }

    /// CLIPBOARD's owner on the session peer's connection, calling into it through `calls`.
    nonisolated func owner(calls: PeerItemCalls) -> ItemFeatureOwner<Void> {
        let end = end
        let link = AgentClipboardLink(calls: calls)
        return ItemFeatureOwner(
            usable: { usable in end.linkChanged(usable == nil ? nil : link) },
            events: { _, event in end.deliver(event, on: link) },
            content: { id, request, _ in end.content(id, request) },
            policy: { [weak self] policy in self?.apply(policy) })
    }

    /// Takes the paste ceiling the host's policy sets, the default when it sets none, at once from any thread —
    /// every publish and pull reads it from then on — and has the end offer at every copy while the policy runs
    /// passthrough, otherwise only at the host's request (``ClipboardEnd/policyChanged(gate:ceilingChanged:)``).
    nonisolated func apply(_ policy: PolicySnapshot) {
        let value = ClipboardPolicyValue(policy)
        let ceiling = ClipboardPasteLimit.fromPolicy(value?.maxPasteBytes ?? 0)
        let changed = pasteCeiling.withLock { held in
            defer { held = ceiling }
            return held != ceiling
        }
        if changed { logger.log(.notice, "The host sets the paste ceiling to \(ceiling, privacy: .public) bytes") }
        end.policyChanged(gate: value?.passthrough == true ? .everyCopy : .onCommand, ceilingChanged: changed)
    }

    /// Whether this session owns the console now: only then does this side offer.
    func setOnConsole(_ onConsole: Bool) {
        end.setMayOffer(onConsole)
    }

    /// Ends the clipboard's connection: nothing more crosses.
    func stop() {
        end.setLink(nil)
    }

    // MARK: What the end did

    private func heard(_ event: ClipboardEndEvent) {
        switch event {
        case .linkChanged(connected: false):
            activity = .disabled
        case .linkChanged(connected: true):
            if case .disabled = activity { activity = .enabled }
        case .readEnded(_, .offered):
            activity = .offeredToHost
        case .published(.written), .published(.writtenWithoutFiles):
            activity = .offeredFromHost
        case .served:
            activity = .sentToHost
        case .landed:
            activity = .receivedFromHost
        case .retracted(let retraction, let ending):
            guard let line = ClipboardRetractionLog.line(retraction, on: .guest, because: ending) else { return }
            logger.log(.notice, "\(line, privacy: .public)")
        case .readBegan, .readEnded, .notAdmitted, .published, .requestRefused, .pasteRefused:
            break
        }
    }
}

/// CLIPBOARD's calls through the session peer's connection.
struct AgentClipboardLink: ClipboardItemLink {
    let calls: PeerItemCalls

    func offerItems(_ offer: ItemOffer, _ completion: @escaping @Sendable (WireError?) -> Void) {
        calls.offerItems(offer, feature: .clipboard, completion)
    }

    func withdrawOffer(_ token: Data, code: ErrorCode) { calls.withdrawOffer(token, code: code) }
    func releaseOffer(_ token: Data) { calls.releaseOffer(token) }
    func refuseOffer(_ token: Data, _ error: WireError) { calls.refuseOffer(token, error) }

    func readItem(_ token: Data, item: UInt32, _ completion: @escaping @Sendable (OfferedItem?) -> Void) {
        calls.readItem(token, item: item, completion)
    }

    func pullItem(_ order: ItemPullOrder, _ completion: @escaping @Sendable (Result<ItemPullID, WireError>) -> Void) {
        calls.pullItem(order, completion)
    }

    func cancelPull(_ id: ItemPullID) { calls.cancelPull(id) }

    func order(
        token: Data, item: UInt32, representation: UInt32, byteCeiling: UInt64, landing: ItemLanding,
        budget: ByteBudget?
    ) throws(WireError) -> ItemPullOrder {
        try calls.order(
            token: token, item: item, representation: representation, byteCeiling: byteCeiling, landing: landing,
            budget: budget)
    }
}
