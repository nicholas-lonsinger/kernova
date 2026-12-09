import Foundation
import KernovaAgentCore
import KernovaAgentHost
import KernovaAgentRuntime
import KernovaClipboardItems
import KernovaFileTree
import KernovaItemTransfer
import KernovaLogging
import KernovaPasteboard
import KernovaStaging
import KernovaSynchronization
import KernovaTransferProgress
import KernovaWire
import Synchronization

/// A VM's clipboard: the host's ``ClipboardEnd`` over the host pasteboard, run over the guest agent's CLIPBOARD
/// items through the agent hub to the feature's console peer, with what it does reported to the VM's transfer
/// report.
///
/// One per VM, for its whole life: its owner is registered with the hub's item router before the hub exists.
@MainActor
@Observable
final class HubClipboardService {
    // MARK: - Observable state

    /// `true` while a console peer carries CLIPBOARD.
    private(set) var isConnected = false

    /// When the Mac's clipboard is offered to the guest: at every copy while passthrough is on, and otherwise only
    /// by the clipboard commands.
    var gate: ClipboardOfferGate {
        access(keyPath: \.gate)
        return end.gate
    }

    // MARK: - Wiring

    /// The host's clipboard end, both directions of it.
    @ObservationIgnored let end: ClipboardEnd<ClipboardHost>

    /// The hub whose console peer carries the clipboard, once ``attach(_:)`` has given it.
    @ObservationIgnored private let hub = Mutex<AgentHub?>(nil)

    /// The VM's name, for logs and reports.
    @ObservationIgnored private let label: @MainActor () -> String

    @ObservationIgnored private let sink: ItemSinkAdapter<POSIXTreeFileSystem>

    nonisolated private static let logger = KernovaLogger(subsystem: "app.kernova", category: "HubClipboardService")

    /// A service over `pasteboard`, offering as `gate` says, landing the guest's representations in clipboard
    /// staging under `stagingRoot` keyed `stagingKey`, its pulls built by `sink`, the hub's item sink, under the
    /// paste ceiling `maxPasteBytes` reads, reporting to `reporter` as the VM `label` names.
    init(
        pasteboard: any ClipboardPasteboard, gate: ClipboardOfferGate, sink: ItemSinkAdapter<POSIXTreeFileSystem>,
        stagingRoot: ProcessStagingRoot, stagingKey: String, maxPasteBytes: @escaping @Sendable () -> Int,
        reporter: ClipboardTransferReporter, label: @escaping @MainActor () -> String
    ) {
        self.sink = sink
        self.label = label
        let stagingLabel = "host-\(stagingKey)"
        end = ClipboardEnd(
            clipboard: NSPasteboardClipboard(
                pasteboard: pasteboard, stagingLabel: stagingLabel, stagingRoot: stagingRoot),
            gate: gate, stagingLabel: stagingLabel, stagingRoot: stagingRoot, pasteCeiling: maxPasteBytes,
            reports: ClipboardEndReports(reporter: reporter, peerName: label), logger: Self.logger)
        end.onEvent = { [weak self] in self?.heard($0) }
        end.setMayOffer(true)
    }

    /// CLIPBOARD's owner on the hub's connections.
    nonisolated func owner() -> ItemFeatureOwner<PeerHandle> {
        let end = end
        return ItemFeatureOwner(
            usable: { [weak self] peer in end.linkChanged(peer.flatMap { self?.link(to: $0) }) },
            events: { [weak self] peer, event in
                guard let link = self?.link(to: peer) else { return }
                end.deliver(event, on: link)
            },
            content: { id, request, _ in end.content(id, request) })
    }

    /// Calls through `hub`, the one built with ``owner()``, before it accepts anything.
    func attach(_ hub: AgentHub) {
        self.hub.withLock { $0 = hub }
    }

    // MARK: - Inputs

    /// Offers as `gate` says from now on; a change ends both sides' offers.
    func setGate(_ gate: ClipboardOfferGate) {
        guard gate != end.gate else { return }
        withMutation(keyPath: \.gate) { end.setGate(gate) }
    }

    /// The paste ceiling may have risen.
    func pasteCeilingChanged() {
        end.pasteCeilingChanged()
    }

    nonisolated private func link(to peer: PeerHandle) -> HubClipboardLink? {
        guard let hub = hub.withLock({ $0 }) else {
            assertionFailure("a console peer before the hub was attached")
            return nil
        }
        return HubClipboardLink(hub: hub, peer: peer, sink: sink)
    }

    // MARK: - What the end did

    private func heard(_ event: ClipboardEndEvent) {
        switch event {
        case .linkChanged(let connected):
            isConnected = connected
            guard connected else { return }
            Self.logger.log(
                .notice, "A guest agent's peer carries the clipboard for '\(self.label(), privacy: .public)'")
        case .retracted(let retraction, let ending):
            guard let line = ClipboardRetractionLog.line(retraction, on: .host(vm: label()), because: ending) else {
                return
            }
            Self.logger.log(.notice, "\(line, privacy: .public)")
        case .readBegan, .readEnded, .notAdmitted, .published, .requestRefused, .served, .landed, .pasteRefused,
            .refusalTold:
            break
        }
    }
}

/// CLIPBOARD's calls through the hub to one peer: each opens only while that peer is CLIPBOARD's console peer.
struct HubClipboardLink: ClipboardHostItemLink {
    let hub: AgentHub
    let peer: PeerHandle
    let sink: ItemSinkAdapter<POSIXTreeFileSystem>

    func offerItems(_ offer: ItemOffer, _ completion: @escaping @Sendable (WireError?) -> Void) {
        hub.offerItems(offer, feature: .clipboard, on: peer) { result in
            if case .failure(let refusal) = result { completion(refusal) } else { completion(nil) }
        }
    }

    func requestOffer(_ token: Data, _ completion: @escaping @Sendable (WireError?) -> Void) {
        hub.requestClipboardOffer(token, on: peer) { result in
            if case .failure(let refusal) = result { completion(refusal) } else { completion(nil) }
        }
    }

    func withdrawOffer(_ token: Data, code: ErrorCode) { hub.withdrawOffer(token, code: code, from: peer) }
    func releaseOffer(_ token: Data) { hub.releaseOffer(token, of: peer) }
    func refuseOffer(_ token: Data, _ error: WireError) { hub.refuseOffer(token, error, of: peer) }

    func readItem(_ token: Data, item: UInt32, _ completion: @escaping @Sendable (OfferedItem?) -> Void) {
        hub.readItem(token, item: item, of: peer, completion)
    }

    func pullItem(_ order: ItemPullOrder, _ completion: @escaping @Sendable (Result<ItemPullID, WireError>) -> Void) {
        hub.pullItem(order, from: peer, completion)
    }

    func cancelPull(_ id: ItemPullID) { hub.cancelPull(id, on: peer) }

    func order(
        token: Data, item: UInt32, representation: UInt32, byteCeiling: UInt64, landing: ItemLanding,
        budget: ByteBudget?
    ) throws(WireError) -> ItemPullOrder {
        try sink.order(
            token: token, item: item, representation: representation, byteCeiling: byteCeiling, landing: landing,
            budget: budget)
    }
}
