#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaAgentCore
import KernovaAgentRuntime
import KernovaClipboardItems
import KernovaItemTransfer
import KernovaLogging
import KernovaSynchronization
import KernovaTransferProgress
import KernovaWire

/// The `XdndSelection` as ``X11DragOut`` reads it.
@MainActor
protocol X11DragSelection: AnyObject {
    /// Moves once at each replacement of the selection.
    var generation: ClipboardGeneration { get }

    /// Calls `changed` at each replacement, while the observation it returns lives.
    func observe(_ changed: @escaping @MainActor () -> Void) -> any ClipboardObservation

    /// The file list the selection's holder names now.
    func readFileList() async -> X11FileListReading
}

extension X11SelectionClipboard: X11DragSelection {}

/// The calls ``X11DragOut`` makes of the connection to the host.
@MainActor
protocol X11DragPeer: AnyObject {
    /// Offers a drag; `completion` hears, on any thread, nil once it is open, or why it is not.
    func offerDrag(_ offer: ItemOffer, _ completion: @escaping @Sendable (WireError?) -> Void)

    /// Withdraws this side's drag offer of `token`.
    func withdrawDrag(_ token: Data)

    /// Answers the host's take `id`.
    func answerTake(_ id: DragTakeID, _ answer: DragTakeAnswer)
}

extension PeerItemCalls: X11DragPeer {
    func offerDrag(_ offer: ItemOffer, _ completion: @escaping @Sendable (WireError?) -> Void) {
        offerItems(offer, feature: .drag, completion)
    }

    func withdrawDrag(_ token: Data) {
        withdrawOffer(token)
    }

    func answerTake(_ id: DragTakeID, _ answer: DragTakeAnswer) {
        answerDragTake(id, answer)
    }
}

/// DRAG on the session peer of a desktop with an X11 display: each drag in the guest that names a file, and whose
/// `XdndSelection` the window manager's client holds (``X11Selection/drag``), is offered to the host, a taken one is
/// handed over by the host cancelling it, and the files its pulls read are served from where they are.
///
/// Observed on Ubuntu 26.04.1 (Mutter 50.1) and Fedora 45 (Mutter 51.2), 2026-12-21, not documented: Mutter claims
/// `XdndSelection` as a drag starts in any Wayland application, and its `text/uri-list` can be read while the button
/// is held. A drag from an X11 application is that application's own to hold, and is not offered: on Ubuntu 26.04.1,
/// with Files run under `GDK_BACKEND=x11`, the host's Escape did not end one (3 of 3). X11 reports no end to a drag.
/// A cancelled drag's list is refused within 0.1 s, while a drag dropped inside the guest may go on answering it. So a
/// refused list, or a selection that moved on, proves a drag over, and an answered one proves nothing.
@MainActor
public final class X11DragOut {
    /// How long between reads of a drag the host is cancelling.
    static let pollInterval: TimeInterval = 0.025

    nonisolated private static let logger = KernovaLogger(subsystem: "app.kernova.agent", category: "DragOut")

    /// The open offer no take has claimed.
    private struct Offer {
        let token: Data
        /// The selection's when it was read.
        let generation: ClipboardGeneration
        let entries: [X11FileList.Entry]
    }

    private let selection: any X11DragSelection
    private let peer: any X11DragPeer
    private let clock: any EngineClock
    /// Held while DRAG is usable: each usability has its own.
    private var observation: (any ClipboardObservation)?
    private var offered: Offer?
    /// Each take under way, with its offer's token and what hands it over.
    private var takes: [DragTakeID: (token: Data, work: Task<Void, Never>)] = [:]
    /// Each taken offer's files, by token, until it ends: where a pull reads each, nil where none can.
    nonisolated private let served = Locked<[Data: [String?]]>([:])
    nonisolated private let inbox = MainActorInbox()

    /// DRAG's owner over `selection`, a clipboard of the display's `XdndSelection`
    /// (``X11SelectionClipboard/init(dragSelectionOf:connectionLost:)``), calling into the connection through `peer`.
    public convenience init(selection: X11SelectionClipboard, peer: PeerItemCalls) {
        self.init(selection: selection, peer: peer, clock: makePlatformEngineClock())
    }

    init(selection: any X11DragSelection, peer: any X11DragPeer, clock: any EngineClock) {
        self.selection = selection
        self.peer = peer
        self.clock = clock
    }

    /// Offers the drags that start while DRAG is usable; once it is not, ends everything under way.
    public func setUsable(_ usable: Bool) {
        guard usable else {
            observation = nil
            offered = nil
            for take in takes.values { take.work.cancel() }
            takes.removeAll()
            served.withLock { $0.removeAll() }
            return
        }
        guard observation == nil else { return }
        observation = selection.observe { [weak self] in self?.selectionChanged() }
    }

    /// The host takes the drag this side offers under `token`.
    public func take(_ id: DragTakeID, token: Data) {
        guard let drag = offered, drag.token == token else {
            Self.logger.log(.notice, "Refused the host's take of a drag this side no longer offers")
            return peer.answerTake(id, .refused(WireError(.dragNotCurrent)))
        }
        offered = nil
        takes[id] = (token, Task { await self.handOver(drag, take: id) })
    }

    /// Take `id` is over without this side ending it.
    public func cancelled(_ id: DragTakeID) {
        takes.removeValue(forKey: id)?.work.cancel()
    }

    /// This side's offer of `token` ended: it serves nothing more.
    public func offerEnded(_ token: Data) {
        if offered?.token == token { offered = nil }
        for (id, take) in takes where take.token == token { cancelled(id) }
        served.withLock { $0[token] = nil }
    }

    /// The file or folder `request` pulls; from any thread.
    public nonisolated func content(_ request: PullRequest) -> Result<ItemContent, WireError> {
        let path = served.withLock { served -> String? in
            guard let paths = served[request.token], paths.indices.contains(Int(request.item)) else { return nil }
            return paths[Int(request.item)]
        }
        guard let path else {
            return .failure(WireError(.itemRepresentationUnavailable, debugDetail: "no such dragged item is served"))
        }
        return .success(.tree(path: path))
    }

    // MARK: - Offering

    private func selectionChanged() {
        guard let observation else { return }
        // The drag it named is over, whatever the selection holds now.
        if let previous = offered {
            offered = nil
            peer.withdrawDrag(previous.token)
        }
        let generation = selection.generation
        Task { await self.offer(at: generation, under: observation) }
    }

    /// Offers the drag the selection holds since `generation`, when it names a file.
    private func offer(at generation: ClipboardGeneration, under observation: any ClipboardObservation) async {
        let reading = await selection.readFileList()
        guard self.observation === observation, selection.generation == generation,
            case .entries(let entries) = reading, entries.contains(where: \.isFile)
        else { return }
        var generator = SystemRandomNumberGenerator()
        let token = Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        offered = Offer(token: token, generation: generation, entries: entries)
        Self.logger.log(.notice, "A drag of files started: offering it to the host")
        peer.offerDrag(ItemOffer(token: token, items: [])) { [weak self, inbox] refusal in
            guard let refusal else { return }
            inbox.send { self?.offerRefused(token, refusal) }
        }
    }

    private func offerRefused(_ token: Data, _ refusal: WireError) {
        guard offered?.token == token else { return }
        offered = nil
        Self.logger.log(.notice, "The drag was not offered: \(refusal.debugDetail, privacy: .public)")
    }

    // MARK: - A take

    /// Hands `drag` over on take `id`: lists it, has the host cancel it, and once the guest's drag is over, sizes it.
    private func handOver(_ drag: Offer, take id: DragTakeID) async {
        let reading = await selection.readFileList()
        guard !Task.isCancelled else { return }
        guard reading == .entries(drag.entries), selection.generation == drag.generation else {
            Self.logger.log(.notice, "Refused the host's take of a drag that is over")
            return end(id, .refused(WireError(.dragNotCurrent)))
        }
        let files = await Task.detached { X11DraggedFiles(drag.entries) }.value
        guard !Task.isCancelled else { return }
        served.withLock { $0[drag.token] = files.files.map(\.path) }
        peer.answerTake(id, .report(.listed(files.files.map(\.offered))))
        peer.answerTake(id, .report(.awaitingCancel))
        guard await isOver(drag) else { return }
        Self.logger.log(.notice, "The guest's drag is over")
        peer.answerTake(id, .report(.cancelled))
        let sizes = await Task.detached { files.sizes() }.value
        guard !Task.isCancelled else { return }
        peer.answerTake(id, .report(.named([])))
        end(id, .caught(sizes: sizes))
    }

    /// Reads `drag`'s list until the guest's drag is over: its holder refuses it, or the selection moved on. A read
    /// that goes unanswered proves nothing, and is made again. False once the take's work is cancelled.
    private func isOver(_ drag: Offer) async -> Bool {
        while true {
            let reading = await selection.readFileList()
            guard !Task.isCancelled else { return false }
            if reading == .refused || reading == .movedOn || selection.generation != drag.generation { return true }
            do { try await clock.sleep(for: Self.pollInterval) } catch { return false }
        }
    }

    private func end(_ id: DragTakeID, _ answer: DragTakeAnswer) {
        takes[id] = nil
        peer.answerTake(id, answer)
    }
}
#endif
