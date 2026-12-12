#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaAgentCore
import KernovaAgentRuntime
import KernovaItemTransfer
import KernovaLogging
import KernovaStaging
import KernovaSynchronization
import KernovaWire

/// A guest agent's clipboard over its session peer's CLIPBOARD items: a ``ClipboardEnd`` over the OS's clipboard,
/// offering only while the session owns the console, and fed the host's policy — whether it offers at every copy or
/// only at the host's request, and the paste ceiling. It tells the host each refusal its end raises, and logs each
/// retraction of the host's clipboard.
@MainActor
public final class SessionPeerClipboard {
    /// The label of the clipboard staging an agent's end lands in, and its clipboard calls its own copies in under.
    static let stagingLabel = "agent"

    /// The guest's clipboard end.
    public let end: ClipboardEnd<ClipboardGuest>

    /// Hears what the end does, each retraction once it is logged.
    public var onEvent: ((ClipboardEndEvent) -> Void)?

    /// The paste ceiling the host's policy sets: what the end's publishes and pulls read, from any thread.
    private let pasteCeiling: Locked<Int>
    /// What CLIPBOARD advertises this side's clipboard takes of the host's offers, as its vocabulary says.
    private nonisolated let offer: ClipboardOffer
    private let logger: KernovaLogger

    /// A clipboard over `clipboard`, landing the host's representations under `stagingRoot` and logging through
    /// `logger`. A paste lands no more than `pasteCeiling` bytes, and a copy is offered only at the host's request,
    /// until the host's policy says otherwise.
    public init(
        clipboard: any PlatformClipboard, stagingRoot: ProcessStagingRoot,
        pasteCeiling: Int = ClipboardPasteLimit.defaultBytes, logger: KernovaLogger
    ) {
        self.logger = logger
        offer = ClipboardOffer(filesAbsence: clipboard.vocabulary.filesAbsence)
        let ceiling = Locked(pasteCeiling)
        self.pasteCeiling = ceiling
        end = ClipboardEnd(
            clipboard: clipboard, gate: .onCommand, stagingLabel: Self.stagingLabel, stagingRoot: stagingRoot,
            pasteCeiling: { ceiling.withLock { $0 } }, logger: logger)
        end.onEvent = { [weak self] in self?.heard($0) }
    }

    private func heard(_ event: ClipboardEndEvent) {
        if case .retracted(let retraction, let ending) = event,
            let line = ClipboardRetractionLog.line(retraction, on: .guest, because: ending)
        {
            logger.log(.notice, "\(line, privacy: .public)")
        }
        onEvent?(event)
    }

    /// CLIPBOARD's owner on the session peer's connection, calling into it through `calls`. Each time the connection
    /// can use CLIPBOARD, it reports CLIPBOARD available with what this side's clipboard takes of the host's offers.
    nonisolated public func owner(calls: PeerItemCalls) -> ItemFeatureOwner<Void> {
        let end = end
        let link = AgentClipboardLink(calls: calls)
        let offer = offer
        return ItemFeatureOwner(
            usable: { usable in
                if usable != nil { calls.report(.clipboard(.available(offer))) }
                end.linkChanged(usable == nil ? nil : link)
            },
            events: { _, event in end.deliver(event, on: link) },
            content: { id, request, _ in end.content(id, request) },
            policy: { [weak self] policy in self?.apply(policy) })
    }

    /// Takes the paste ceiling the host's policy sets, the default when it sets none, at once from any thread —
    /// every publish and pull reads it from then on — and has the end offer at every copy while the policy runs
    /// passthrough, otherwise only at the host's request (``ClipboardEnd/policyChanged(gate:ceilingChanged:)``).
    nonisolated public func apply(_ policy: PolicySnapshot) {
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
    public func setOnConsole(_ onConsole: Bool) {
        end.setMayOffer(onConsole)
    }

    /// Ends the clipboard's connection: nothing more crosses.
    public func stop() {
        end.setLink(nil)
    }
}

/// CLIPBOARD's calls through the session peer's connection.
struct AgentClipboardLink: ClipboardGuestItemLink {
    let calls: PeerItemCalls

    func tellRefusal(_ refusal: ClipboardRefusalValue, _ completion: @escaping @Sendable (WireError?) -> Void) {
        calls.tellClipboardRefusal(refusal, completion)
    }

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
        account: ByteBudget.Account?
    ) throws(WireError) -> ItemPullOrder {
        try calls.order(
            token: token, item: item, representation: representation, byteCeiling: byteCeiling, landing: landing,
            account: account)
    }
}
#endif
