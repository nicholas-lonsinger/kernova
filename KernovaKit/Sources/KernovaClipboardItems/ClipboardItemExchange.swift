#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import Dispatch
import KernovaAgentCore
import KernovaAgentRuntime
import KernovaLogging
import KernovaStaging
import KernovaSynchronization
import KernovaWire

/// One end's clipboard over CLIPBOARD items, the same at the host and every guest agent, over whichever
/// connection can use the feature now. Its current clipboard is one of: this side's offer, the far side's offer
/// it published, or nothing — never two at once.
///
/// - This side's offer is one ``ClipboardLocalOffer``, each pull of it served from it, withdrawn once the
///   clipboard it was read from moves on (``ClipboardLocalOffer/whenMovedOn(_:)``). Making one ends the far
///   side's (``onRemoteOfferEnded`` hears `.superseded`), and the source lives only while its offer does: a new
///   connection carries only a copy made after it came up, never a source held from before.
/// - The far side's offer arrives as ``ClipboardRemoteOffer``, its items read whole, for the end to publish.
///   Taking it withdraws this side's offer.
/// - Offers made before either side saw the other's cross: the connection releases every far-side offer before
///   it opens one of this side's, so a far-side offer arriving while this side's is sent or open crossed it. The
///   host's wins (``side``).
/// - The far side's offer is taken only as this end's gate admits it (``gate``): every one while this end offers at
///   every copy; while it offers on command, only the answer to the request it has open and — at a guest — the
///   host's own commands. Changing the gate ends every offer and request of either side's that this end sent or
///   took.
/// - The host's request that the guest offer its clipboard is no offer: the guest answers it once, with an offer
///   naming it or a refusal. An offer of the host's that opens before the answer is taken ends it unheard.
/// - A connection's leaving ends every offer and request it carried: what an end wrote of the far side's is the
///   end's to retract, since nothing more of it can be pulled.
///
/// What the answers to its offers, requests and item reads, and each pull that lands, bring to the main actor reaches
/// it through the end's one inbox, in order with the events ``deliver(_:on:)`` sends there. The answer opening a pull
/// is handled where it arrives, as the pull's progress and end are, so a paste waiting on a pull never needs the main
/// actor; so is each serve of this side's offers, whose readouts an end that reports shows
/// (``ClipboardOfferServes``).
@MainActor
public final class ClipboardItemExchange {
    /// Which end an exchange is: the one end of a crossing whose copy wins.
    public enum Side: Sendable {
        /// The host's: a guest offer that crossed the host's is refused unread, since the host's copy is already on
        /// its way to the guest.
        case host
        /// A guest agent's: it takes a host offer that crossed its own.
        case guest

        /// Whether, while this end offers on command, it takes a far-side offer answering no request of its own:
        /// a guest does, since its host offers then only by the host's own command; the host does not, since a
        /// guest has no command and offers then only to answer the host's request.
        var takesFarSideCommands: Bool { self == .guest }
    }

    /// The host's request that this side offer its clipboard, which this side answers once: with an offer
    /// (``offer(_:answering:)``), or a refusal (``refuseRequest(_:_:)``).
    struct OfferRequest: Sendable, Hashable {
        let token: Data
    }

    /// Why nothing the far side offered for this end's request (``requestOffer(on:)``) was taken.
    public enum RequestRefusal: Sendable, Equatable {
        /// Its clipboard holds nothing to copy (`CLIPBOARD_NOTHING_TO_COPY`).
        case nothingToCopy
        /// Its clipboard holds nothing it could read: files none of which it could read, or a holder that did not
        /// answer (`READ_FAILED`).
        case unreadable
        /// The request, or its answer, ended for another reason.
        case failed(WireError)
    }

    /// How the far side's offer stopped being this end's clipboard.
    public enum RemoteEnding: Sendable, Equatable {
        /// The far side withdrew it — its clipboard moved on, it offered anew, it could no longer supply what it
        /// offered, or, the host, its user cancelled this side's pulls of it; the withdrawal does not say which.
        case byFarSide
        /// This side made a copy of its own.
        case superseded
        /// The clipboard setting changed — this end's gate (``setGate(_:)``), or the far side's, which withdraws
        /// it `DISABLED_BY_POLICY` — and ended it: the far side's clipboard may hold it still.
        case settingChanged
        /// The link ended — the connection left, or the feature stopped being usable on either side — so nothing
        /// more of it can be pulled; the far side's clipboard may hold it still, and the next link carries only
        /// its next copy.
        case linkLost
        /// This side's user cancelled a paste of it on its readout: this side pulls nothing more of it, and the
        /// far side's clipboard holds it still. What pastes it again is a new offer of it: the far side's next copy
        /// while it offers at every copy, and while it offers on command, also the host's command that offers that
        /// clipboard as it stands — Copy Guest Clipboard to Mac, or Copy Mac Clipboard to Guest.
        case cancelledHere
    }

    /// Hears each offer of the far side once its items are read: it is this end's clipboard now.
    var onRemoteOffer: ((ClipboardRemoteOffer) -> Void)?
    /// Hears each offer of the far side that stopped being this end's clipboard, and how.
    var onRemoteOfferEnded: ((_ offer: ClipboardRemoteOffer, _ ending: RemoteEnding) -> Void)?
    /// The host: whether a copy of this side's own exists that it has not offered yet, which a crossing guest
    /// offer must lose to. False by default.
    var holdsUnsentCopy: () -> Bool = { false }
    /// The host: a guest offer was refused for crossing a copy of this side's; offer that copy now.
    var onCrossingRefused: (() -> Void)?
    /// Hears each pull of this side's offer that it served.
    var onServed: (() -> Void)?
    /// Hears each pull of the far side's offer that landed here.
    var onLanded: (() -> Void)?
    /// A guest: the host asks this side to offer its clipboard, to be answered once.
    var onOfferRequested: ((OfferRequest) -> Void)?
    /// The host: nothing the far side offered for this end's request was taken, and why; an answer naming only
    /// what this end's clipboard holds already (`CLIPBOARD_ALREADY_HELD`) ends it unheard.
    var onRequestRefused: ((RequestRefusal) -> Void)?
    /// The host: hears each refusal the guest tells it, told from the guest's side.
    var onRefusalTold: ((ClipboardRefusalValue) -> Void)?

    /// The far side's offer this end published, while it is this end's clipboard.
    private var remote: ClipboardRemoteOffer?

    /// Which end this is.
    let side: Side
    /// Which far-side offers this end takes, which only ``setGate(_:)`` changes.
    private(set) var gate: ClipboardOfferGate
    private var link: (any ClipboardItemLink)?

    /// This side's offer on `link`.
    private enum Local {
        case none
        /// Sent and not yet answered: once it opens, it is served from `source`.
        case opening(token: Data, source: ClipboardLocalOffer)
        /// This end's clipboard, served from `source`.
        case open(token: Data, source: ClipboardLocalOffer)
    }

    private var local = Local.none
    /// This side's offers withdrawn while they opened, by token, with the code each is withdrawn with once it opens.
    private var abandoned: [Data: ErrorCode] = [:]
    /// This side's open offer: its token and the source it is served from.
    private var openLocal: (token: Data, source: ClipboardLocalOffer)? {
        if case .open(let token, let source) = local { (token, source) } else { nil }
    }
    /// The host: this end's request on `link` (``requestOffer(on:)``), until the offer answering it is taken or
    /// the request is refused (``onRequestRefused``) — or, unheard, until a later request, a gate change, an offer
    /// of this side's opening, or the answer arriving across one.
    private var request: Request?

    /// The host's request.
    private struct Request {
        let token: Data
        /// The far side's offer answering it, once it arrived whole, while its items are read.
        var answer: Data?
    }

    /// A guest: the host's requests on `link` still to be answered.
    private var requests: Set<Data> = []
    /// The tokens of the far side's offers whose items are still being read.
    private var reading: Set<Data> = []
    private var nextGeneration: UInt64 = 1
    private let staging: ClipboardFileStaging
    private let pasteCeiling: @Sendable () -> Int
    private let pulls = ClipboardPullRegistry()
    private let serves = ClipboardServeWaits()
    /// The serves of each offer of this side's, by token, while the offer is open or a serve of it is in flight; only
    /// an end that reports keeps them.
    nonisolated private let offerServes = Locked<[Data: ClipboardOfferServes]>([:])
    nonisolated private let inbox: MainActorInbox
    private let reports: ClipboardEndReports?
    private let logger: KernovaLogger

    /// An exchange taking the far side's offers as `gate` admits them, landing their representations in clipboard
    /// staging labelled `stagingLabel` under `stagingRoot`, reading the paste ceiling from `pasteCeiling` each
    /// time a pull needs it, reporting the runs of each offer's pulls, and of the far side's pulls of this side's
    /// offers, as `reports` says — none when nil — and running what reaches it off the main actor through `inbox`.
    init(
        side: Side, gate: ClipboardOfferGate, stagingLabel: String, stagingRoot: ProcessStagingRoot,
        pasteCeiling: @escaping @Sendable () -> Int, reports: ClipboardEndReports?, inbox: MainActorInbox,
        logger: KernovaLogger
    ) {
        self.side = side
        self.gate = gate
        staging = ClipboardFileStaging(label: stagingLabel, root: stagingRoot)
        self.pasteCeiling = pasteCeiling
        self.reports = reports
        self.inbox = inbox
        self.logger = logger
    }

    // MARK: The connection

    /// Runs over `link` from now on, or over nothing; this sends nothing. Every offer and request the connection
    /// before carried ends here: the far side's offer as `.linkLost`, its pulls cancelled; this side's, whose
    /// ends follow as events; and a request of either side's, this end's refused if its answer was not taken.
    func setLink(_ link: (any ClipboardItemLink)?) {
        self.link = link
        local = .none
        abandoned.removeAll()
        requests.removeAll()
        let unanswered = request
        request = nil
        reading.removeAll()
        if let remote {
            self.remote = nil
            remote.close(.interrupted)
            onRemoteOfferEnded?(remote, .linkLost)
        }
        if unanswered != nil {
            onRequestRefused?(.failed(WireError(.cancelled, debugDetail: "the connection left")))
        }
    }

    // MARK: The gate

    /// Takes the far side's offers as `gate` admits them from now on, ending everything either side's offers
    /// carried before: this side's offer is withdrawn `DISABLED_BY_POLICY`; the far side's is let go, ending as
    /// `.settingChanged`, and so is each still being read, unread; this end's request is called off unheard, and
    /// each of the host's this end has yet to answer is refused `DISABLED_BY_POLICY`.
    func setGate(_ gate: ClipboardOfferGate) {
        self.gate = gate
        withdrawLocal(.settingChanged)
        for token in reading { link?.releaseOffer(token) }
        reading.removeAll()
        if let request { link?.withdrawOffer(request.token, code: .disabledByPolicy) }
        request = nil
        for token in requests { link?.refuseOffer(token, WireError(.disabledByPolicy)) }
        requests.removeAll()
        guard let remote else { return }
        self.remote = nil
        remote.release(.interrupted)
        onRemoteOfferEnded?(remote, .settingChanged)
    }

    /// Whether this end takes the far side's offer `header` under its gate: one answering a request only while
    /// it is this end's request and nothing answered it yet, whatever the gate; any other while this end offers
    /// at every copy, or — while it offers on command — when it takes the far side's commands
    /// (``Side/takesFarSideCommands``).
    private func admits(_ header: ItemSetHeaderValue) -> Bool {
        guard header.request.isEmpty else { return header.request == request?.token && request?.answer == nil }
        switch gate {
        case .everyCopy: return true
        case .onCommand: return side.takesFarSideCommands
        }
    }

    // MARK: This side's offer

    /// Makes `source`, which holds at least one item, this end's clipboard and offers it on the connection,
    /// withdrawing this side's offer before it and ending the far side's, answering the host's `request` when one
    /// is named, which is released once the offer opens. Once it opens, this end's own request ends unheard
    /// (``requestCrossed(_:on:)``). The offer is withdrawn once the clipboard it was read from moves on from it.
    /// False when nothing was sent: `request` was answered or ended already, or no connection carries the
    /// clipboard.
    @discardableResult
    func offer(_ source: ClipboardLocalOffer, answering request: OfferRequest?) -> Bool {
        if let request, requests.remove(request.token) == nil { return false }
        supersedeRemote()
        guard let link else { return false }
        // A far-side offer still being read predates this side's offer too.
        for token in reading { link.releaseOffer(token) }
        reading.removeAll()
        withdrawLocal(.offeredAnew)
        let token = Self.freshToken()
        local = .opening(token: token, source: source)
        if let reports {
            let served = ClipboardOfferServes(
                items: source.items, concealed: source.concealed, readouts: reports.readouts(),
                pasteLimit: pasteCeiling, withdraw: { [weak self] in self?.servesCancelled(token) })
            offerServes.withLock { $0[token] = served }
        }
        let held = self.request?.token
        let offer = ItemOffer(
            token: token, concealed: source.concealed, items: source.items, request: request?.token ?? Data())
        send(offer, on: link) { [weak self] opened in
            self?.answered(token, opened: opened)
            if opened, let held { self?.requestCrossed(held, on: link) }
            guard let request else { return }
            if opened {
                link.releaseOffer(request.token)
            } else {
                link.refuseOffer(request.token, WireError(.cancelled, debugDetail: "the answer was not opened"))
            }
        }
        source.whenMovedOn { [weak self, weak source] in
            guard let self, let source else { return }
            self.movedOn(from: source)
        }
        return true
    }

    /// The clipboard `source` was read from moved on: this side's offer of it, sent or open, is withdrawn.
    private func movedOn(from source: ClipboardLocalOffer) {
        switch local {
        case .opening(_, let offered), .open(_, let offered):
            guard offered === source else { return }
            logger.log(.notice, "The clipboard moved on from what this side offered: the offer is withdrawn")
            withdrawLocal(.movedOn)
        case .none:
            return
        }
    }

    /// The connection answered this side's offer `token`: it is this end's clipboard now, unless something
    /// withdrew or replaced it while it opened, when it is withdrawn at once.
    private func answered(_ token: Data, opened: Bool) {
        // An offer that did not open has no end to come, and nothing of it is served.
        if !opened { offerServes.withLock { $0[token] = nil } }
        guard case .opening(let opening, let source) = local, opening == token else {
            let code = abandoned.removeValue(forKey: token) ?? .cancelled
            if opened { link?.withdrawOffer(token, code: code) }
            return
        }
        guard opened else {
            local = .none
            return
        }
        local = .open(token: token, source: source)
    }

    /// A Cancel on a readout of the far side's pulls of this side's offer `token` spent it: while it is this end's
    /// clipboard it is withdrawn `CANCELLED`, so the far side's pulls end and its clipboard stops holding it. This
    /// side's clipboard keeps what it holds.
    private func servesCancelled(_ token: Data) {
        guard openLocal?.token == token else { return }
        logger.log(.notice, "A Cancel withdrew this side's clipboard offer from the far side")
        withdrawLocal(.cancelled)
    }

    /// Sends `offer` on `link`, hearing on the main actor whether it opened.
    private func send(
        _ offer: ItemOffer, on link: any ClipboardItemLink, _ opened: @escaping @MainActor (Bool) -> Void
    ) {
        let logger = logger
        let inbox = inbox
        let count = offer.items.count
        link.offerItems(offer) { refusal in
            if let refusal {
                logger.log(
                    .notice, "The clipboard offer was not opened: \(String(describing: refusal), privacy: .public)")
            } else {
                logger.log(.notice, "Offered the clipboard: \(count, privacy: .public) item(s)")
            }
            inbox.send { opened(refusal == nil) }
        }
    }

    /// Why this side withdraws its offer.
    enum Withdrawal {
        /// The clipboard it was read from moved on: a run of the far side's pulls it cuts short fails only if its
        /// readout had been shown.
        case movedOn
        /// This side offers its clipboard again, as it stands.
        case offeredAnew
        /// The far side's offer became this end's clipboard.
        case farSideOffered
        /// What it was read from can no longer supply a representation it offers.
        case unavailable
        /// This side's user cancelled the far side's pulls of it on their readout.
        case cancelled
        /// The clipboard setting changed.
        case settingChanged
        /// This side may no longer offer.
        case mayNotOffer

        /// The code the offer is RESET with, as ``ClipboardItemExchange/ending(_:)`` reads it at the far side.
        var code: ErrorCode {
            switch self {
            case .movedOn, .offeredAnew, .farSideOffered, .unavailable, .cancelled: .cancelled
            case .settingChanged: .disabledByPolicy
            case .mayNotOffer: .capabilityWithdrawn
            }
        }

        /// How it leaves a run of the far side's pulls of the offer that it cuts short. One this side's user chose —
        /// a Cancel, or the clipboard offered again, which the far side's clipboard then holds — is reported by
        /// nothing, and neither is one that follows the far side's own copy, nor, once the clipboard has moved on, a
        /// run whose readout nobody saw.
        var cut: ClipboardOfferCut {
            switch self {
            case .movedOn: .failedIfRevealed(.sourceChanged)
            case .unavailable: .failed(.itemFailed(.unsupplied))
            case .offeredAnew, .farSideOffered, .cancelled: .retired
            case .settingChanged, .mayNotOffer: .interrupted
            }
        }
    }

    /// Withdraws this side's offer, sent or open, for `withdrawal`, which its serves hear before the end it causes.
    /// The far side's offer, if it is this end's clipboard, stays so.
    func withdrawLocal(_ withdrawal: Withdrawal) {
        let withdrawn = local
        local = .none
        switch withdrawn {
        case .none:
            return
        case .opening(let token, _):
            offerServes.withLock { $0[token] }?.withdrawing(withdrawal.cut)
            abandoned[token] = withdrawal.code
        case .open(let token, _):
            offerServes.withLock { $0[token] }?.withdrawing(withdrawal.cut)
            link?.withdrawOffer(token, code: withdrawal.code)
        }
    }

    /// Ends the far side's offer as this end's clipboard, this side's own copy superseding it, and releases it: this
    /// side pulls nothing more of it.
    private func supersedeRemote() {
        guard let remote else { return }
        self.remote = nil
        remote.release(.retired)
        onRemoteOfferEnded?(remote, .superseded)
    }

    /// The host: whether the guest made the offer arriving now before it saw one of this side's still on the
    /// connection — sent, open, or withdrawn while it opened, each of which the guest's connection releases before
    /// it opens an offer of its own — or while this side holds a copy it has yet to offer.
    private var crossed: Bool {
        guard case .none = local, abandoned.isEmpty else { return true }
        return holdsUnsentCopy()
    }

    // MARK: Requests

    /// The host: asks the far side, over `link` — the one this end runs over — to offer its clipboard as it
    /// stands now, by a request whose answer this end takes whatever its gate, unless an offer of this side's
    /// comes first: one that opens before the answer is taken (``requestCrossed(_:on:)``), or one the answer
    /// arrives across (``Side/host``). A request whose answer is not taken otherwise is refused, once
    /// (``onRequestRefused``). A request made while one is open replaces it.
    func requestOffer(on link: any ClipboardHostItemLink) {
        if let open = request { link.withdrawOffer(open.token, code: .itemOfferReplaced) }
        let token = Self.freshToken()
        request = Request(token: token)
        let logger = logger
        let inbox = inbox
        link.requestOffer(token) { [weak self] refusal in
            guard let refusal else { return logger.log(.notice, "Asked the far side for its clipboard") }
            logger.log(
                .notice,
                "The request for the far side's clipboard was not opened: \(String(describing: refusal), privacy: .public)"
            )
            inbox.send { self?.requestEnded(token, refusedWith: refusal) }
        }
    }

    /// An offer of this side's opened while this end's request `token` was held: every far-side clipboard offer
    /// was let go by then — one being read as the offer was sent, the rest as it opened — so the request ends
    /// unheard, withdrawn from a far side yet to answer it. The open is answered before any event it caused, so
    /// the request is gone before the `.requestEnded` its answer's release brings.
    private func requestCrossed(_ token: Data, on link: any ClipboardItemLink) {
        guard request?.token == token else { return }
        request = nil
        link.withdrawOffer(token, code: .itemOfferReplaced)
    }

    /// The host's request `token` ended as `closure` says. Its answer, had one arrived whole, came first: one this
    /// end is reading decides the request; with none, the request is refused, `.completed` included.
    private func requestEnded(_ token: Data, _ closure: StreamClosure) {
        guard let request, request.token == token, request.answer == nil else { return }
        switch closure {
        case .resetByPeer(let error), .resetLocally(let error):
            requestEnded(token, refusedWith: error)
        default:
            requestEnded(token, refusedWith: WireError(.cancelled, debugDetail: "no answer arrived whole"))
        }
    }

    /// The far side's offer `token` ended before this end took it: the request it answers is refused.
    private func answerLost(_ token: Data) {
        guard let request, request.answer == token else { return }
        requestEnded(request.token, refusedWith: WireError(.cancelled, debugDetail: "the answer ended untaken"))
    }

    /// The host's request `token` was refused with `error`: by the far side or the connection, or by its answer
    /// ending before this end took it.
    private func requestEnded(_ token: Data, refusedWith error: WireError) {
        guard request?.token == token else { return }
        request = nil
        guard let refusal = Self.refusal(error) else {
            return logger.log(.notice, "The far side's clipboard holds only what this side's holds already")
        }
        onRequestRefused?(refusal)
    }

    /// Why a request refused with `error` was refused; nil for `CLIPBOARD_ALREADY_HELD`, an answer nobody is told
    /// of.
    static func refusal(_ error: WireError) -> RequestRefusal? {
        switch error.code {
        case .clipboardNothingToCopy: .nothingToCopy
        case .readFailed: .unreadable
        case .clipboardAlreadyHeld: nil
        default: .failed(error)
        }
    }

    /// A guest: refuses the host's `request` with `error`, which says why this side offers nothing.
    func refuseRequest(_ request: OfferRequest, _ error: WireError) {
        guard requests.remove(request.token) != nil else { return }
        link?.refuseOffer(request.token, error)
    }

    /// The host's request `token` arrived: a guest answers it once; the host takes none.
    private func receivedRequest(_ token: Data, on link: any ClipboardItemLink) {
        guard side == .guest, let onOfferRequested else {
            logger.log(.notice, "Refused a request for this side's clipboard, which this side does not answer")
            return link.refuseOffer(token, WireError(.unsupportedKind))
        }
        requests.insert(token)
        onOfferRequested(OfferRequest(token: token))
    }

    private static func freshToken() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    // MARK: Serving

    /// The content of the representation of this side's offer that pull `id`'s `request` pulls, served from its
    /// source, the pull a unit of its offer's serves from now. Called on the pull's own queue, never the main thread:
    /// it waits for the main actor to read the source, and for as long as a promise it calls in takes, until the pull
    /// or its offer ends.
    nonisolated func content(_ id: ItemPullID, _ request: PullRequest) -> Result<ItemContent, WireError> {
        offerServes.withLock { $0[request.token] }?.contentAsked(id, request)
        return serves.content(id, token: request.token) { await self.serve(request) }
    }

    /// Serves `request` from this side's offer: its content, and the grant a FILE or FOLDER is read under.
    private func serve(_ request: PullRequest) async -> ClipboardServeWaits.Answer {
        guard let offered = openLocal, offered.token == request.token else {
            return .init(.failure(WireError(.itemOfferStale, debugDetail: "not this side's open offer")))
        }
        let source = offered.source
        do throws(ClipboardServeError) {
            let served = try await source.serve(
                item: Int(request.item), representation: Int(request.representation), byteCeiling: request.byteCeiling)
            onServed?()
            switch served.representation {
            case .bytes(let data):
                return .init(.success(.inline(data)))
            case .file(let url), .folder(let url):
                return .init(.success(.tree(path: url.path)), access: served.access)
            case .item(let url, let name):
                return .init(.success(.tree(path: url.path, name: Data(name.bytes))), access: served.access)
            }
        } catch {
            switch error {
            case .movedOn:
                movedOn(from: source)
                return .init(.failure(WireError(.itemOfferStale, debugDetail: "the clipboard moved on")))
            case .unavailable:
                // What the offer was read from is gone, so it can serve nothing more: it ends.
                if openLocal?.source === source { withdrawLocal(.unavailable) }
                return .init(.failure(WireError(.itemRepresentationUnavailable, debugDetail: "the source is gone")))
            case .readFailed:
                return .init(.failure(WireError(.readFailed, debugDetail: "the source could not be read")))
            case .tooLarge(let limitBytes):
                return .init(
                    .failure(WireError(.tooLarge, limit: limitBytes, debugDetail: "the source holds more than it")))
            }
        }
    }

    // MARK: The far side's offer

    /// Hands `event`, of the connection `link` names, to the exchange from any thread: a pull's progress and end, and
    /// what a serve or an offer of this side's tells its serves, at once, where they arrive; every other event the
    /// exchange acts on through the inbox.
    nonisolated func deliver(_ event: ItemTransferEvent, on link: any ClipboardItemLink) {
        switch event {
        case .pullEnded(_, let id, let result):
            pulls.ended(id, result)
        case .pullAdvanced(_, let id, let landing):
            pulls.advanced(id, landing)
        case .serveAdvanced(_, _, let request, let progress):
            offerServes.withLock { $0[request.token] }?.advanced(request, progress)
        case .serveEnded(_, let id, let request, let result):
            servesHeard(request.token) { $0.serveEnded(id, request, result) }
            inbox.send { [weak self] in self?.handle(event, on: link) }
        case .offerEnded(_, .local, let token, let closure):
            servesHeard(token) { $0.offerEnded(closure) }
            inbox.send { [weak self] in self?.handle(event, on: link) }
        case .offerRequested, .requestEnded, .offerReceived, .offerEnded, .clipboardRefused:
            inbox.send { [weak self] in self?.handle(event, on: link) }
        }
    }

    /// Hands the serves of this side's offer `token` what `tell` tells them, and lets them go once it says nothing
    /// more reaches them. Every serve's end and its offer's arrive on the connection's one queue.
    nonisolated private func servesHeard(_ token: Data, _ tell: (ClipboardOfferServes) -> Bool) {
        guard let served = offerServes.withLock({ $0[token] }), tell(served) else { return }
        offerServes.withLock { _ = $0.removeValue(forKey: token) }
    }

    private func handle(_ event: ItemTransferEvent, on link: any ClipboardItemLink) {
        serves.end(by: event)
        switch event {
        case .offerRequested(let token):
            receivedRequest(token, on: link)
        case .requestEnded(.local, let token, let closure):
            requestEnded(token, closure)
        case .requestEnded(.remote, let token, _):
            requests.remove(token)
        case .offerReceived(let header):
            received(header, on: link)
        case .offerEnded(_, .local, let token, _):
            guard token == openLocal?.token else { return }
            local = .none
        case .offerEnded(_, .remote, let token, let closure):
            if reading.remove(token) != nil { answerLost(token) }
            guard let remote, remote.token == token else { return }
            self.remote = nil
            let ending = Self.ending(closure)
            remote.close(ending == .byFarSide ? .failed(.sourceChanged) : .interrupted)
            onRemoteOfferEnded?(remote, ending)
        case .clipboardRefused(let refusal):
            onRefusalTold?(refusal)
        case .pullEnded, .pullAdvanced, .serveAdvanced, .serveEnded:
            break
        }
    }

    /// How a far-side offer that ended with `closure` stopped being this end's clipboard, the same at both ends.
    /// Only the far side withdrawing it is `.byFarSide`: RESET `CANCELLED`, or `ITEM_OFFER_REPLACED` from the far
    /// side's connection opening its next offer while that one was still open. `DISABLED_BY_POLICY` is the
    /// clipboard setting changing. Every other end, `CAPABILITY_WITHDRAWN` from a side the feature stopped being
    /// usable on included, is the link ending: the far side's clipboard may hold it still.
    static func ending(_ closure: StreamClosure) -> RemoteEnding {
        guard case .resetByPeer(let error) = closure else { return .linkLost }
        switch error.code {
        case .cancelled, .itemOfferReplaced: return .byFarSide
        case .disabledByPolicy: return .settingChanged
        default: return .linkLost
        }
    }

    /// Releases `remote`, which this end's clipboard no longer holds: this side pulls nothing more of it, and
    /// what it landed stays servable.
    func release(_ remote: ClipboardRemoteOffer) {
        if self.remote === remote { self.remote = nil }
        remote.release(.retired)
    }

    /// A Cancel on a readout of `remote`'s pulls spent it: while it is this end's clipboard, it is released and
    /// ends as `.cancelledHere`.
    private func cancelledHere(_ remote: ClipboardRemoteOffer) {
        guard self.remote === remote else { return }
        self.remote = nil
        remote.release(.retired)
        onRemoteOfferEnded?(remote, .cancelledHere)
    }

    /// Reads every item of the far side's offer `header`, then hands the offer over, unless it ended meanwhile.
    /// First an offer this end's gate does not admit is refused unread `DISABLED_BY_POLICY` (``admits(_:)``),
    /// and the host refuses, unread, a guest offer that crosses a copy of its own.
    private func received(_ header: ItemSetHeaderValue, on link: any ClipboardItemLink) {
        guard admits(header) else {
            logger.log(.notice, "Refused, unread, a far-side clipboard offer this end's gate does not admit")
            return link.refuseOffer(header.token, WireError(.disabledByPolicy))
        }
        if side == .host, crossed {
            logger.log(.notice, "Refused a guest clipboard offer that crossed the host's newer copy")
            if !header.request.isEmpty { request = nil }
            link.releaseOffer(header.token)
            onCrossingRefused?()
            return
        }
        if let remote {
            // The far side replaced its offer: its RESET comes first, so this is only a connection's offer.
            self.remote = nil
            remote.close(.interrupted)
        }
        if !header.request.isEmpty { request?.answer = header.token }
        reading.insert(header.token)
        let inbox = inbox
        readOfferedItems(count: header.count, { link.readItem(header.token, item: $0, $1) }) { [weak self] items in
            inbox.send { self?.read(header, items, on: link) }
        }
    }

    private func read(_ header: ItemSetHeaderValue, _ items: [OfferedItem]?, on link: any ClipboardItemLink) {
        guard reading.remove(header.token) != nil else { return }
        guard let items, !items.isEmpty else {
            logger.log(
                .notice,
                items == nil
                    ? "The far side's clipboard offer ended before its items were read"
                    : "Refused a clipboard offer of no items")
            link.releaseOffer(header.token)
            return answerLost(header.token)
        }
        if request?.answer == header.token { request = nil }
        let remote = remoteOffer(header, items, on: link)
        withdrawLocal(.farSideOffered)
        self.remote = remote
        logger.log(.notice, "Received a clipboard offer: \(items.count, privacy: .public) item(s)")
        onRemoteOffer?(remote)
    }

    /// The far side's offer `header` of `items`, its pulls landing in a staging generation of its own.
    private func remoteOffer(
        _ header: ItemSetHeaderValue, _ items: [OfferedItem], on link: any ClipboardItemLink
    ) -> ClipboardRemoteOffer {
        let generation = nextGeneration
        nextGeneration += 1
        let ceiling = pasteCeiling
        let inbox = inbox
        return ClipboardRemoteOffer(
            header: header, items: items, link: link, staging: staging, generation: generation,
            ceiling: { UInt64(clamping: max(ceiling(), 0)) }, registry: pulls, logger: logger,
            readouts: reports?.readouts(),
            landed: { [weak self] in inbox.send { self?.onLanded?() } },
            cancelled: { [weak self] in self?.cancelledHere($0) })
    }
}

/// The waits of the pulls this side serves, each ended by its pull's end or its offer's: every pull's content is
/// asked for once and its `.serveEnded` arrives once, in either order, and an entry lasts until both have. A pull's
/// FILE or FOLDER is read after its content is answered, until the pull's serve ends, so the entry holds the grant
/// it is read under until then and gives it back there, whatever else still refers to it.
public final class ClipboardServeWaits: Sendable {
    /// A pull's content, and the grant its FILE or FOLDER is read under.
    public struct Answer: Sendable {
        /// What the pull is served.
        public let content: Result<ItemContent, WireError>
        /// The grant a FILE or FOLDER is read under, nil when it needs none.
        public let access: (any ClipboardAccessHold)?

        /// `content`, read under `access`.
        public init(_ content: Result<ItemContent, WireError>, access: (any ClipboardAccessHold)? = nil) {
            self.content = content
            self.access = access
        }
    }

    /// One pull's wait for its content: the first answer wins.
    private final class Wait: Sendable {
        let token: Data
        private let answered = Locked<Answer?>(nil)
        private let signal = DispatchSemaphore(value: 0)

        init(token: Data) {
            self.token = token
        }

        /// Answers the wait with `answer`; a wait answered already gives `answer`'s grant back.
        func answer(_ answer: Answer) {
            let first = answered.withLock { answered -> Bool in
                guard answered == nil else { return false }
                answered = answer
                return true
            }
            if first { signal.signal() } else { answer.access?.release() }
        }

        /// Parks the calling thread until the first answer.
        func result() -> Answer {
            signal.wait()
            guard let answer = answered.withLock({ $0 }) else { preconditionFailure("a wait signalled unanswered") }
            return answer
        }
    }

    private enum Entry {
        /// Its content is being served.
        case serving(Wait)
        /// Its content was served, and is read under `access`; its end is still to come.
        case served(access: (any ClipboardAccessHold)?)
        /// Its serve ended; its content is still to be asked for, or to be answered.
        case ended
    }

    /// No waits.
    public init() {}

    private let entries = Locked<[ItemPullID: Entry]>([:])

    /// The content of pull `id`, of this side's offer `token`, which `serve` answers on the main actor: the
    /// calling thread, never the main one, waits there for the answer, or for the pull or its offer to end.
    public func content(
        _ id: ItemPullID, token: Data, serve: @escaping @MainActor @Sendable () async -> Answer
    ) -> Result<ItemContent, WireError> {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let opened = entries.withLock { entries -> Wait? in
            if case .ended = entries[id] {
                entries[id] = nil
                return nil
            }
            let wait = Wait(token: token)
            entries[id] = .serving(wait)
            return wait
        }
        guard let wait = opened else {
            return .failure(WireError(.cancelled, debugDetail: "the pull ended before it was served"))
        }
        let serving = Task { @MainActor in wait.answer(await serve()) }
        let answer = wait.result()
        serving.cancel()
        let held = entries.withLock { entries -> Bool in
            guard case .serving = entries[id] else {
                entries[id] = nil
                return false
            }
            entries[id] = .served(access: answer.access)
            return true
        }
        if !held { answer.access?.release() }
        return answer.content
    }

    /// Ends the waits `event` ends: a pull's at its `.serveEnded`, every pull's of an offer of this side's at
    /// its `.offerEnded`.
    public func end(by event: ItemTransferEvent) {
        switch event {
        case .serveEnded(_, let id, _, _):
            let entry = entries.withLock { entries -> Entry? in
                let entry = entries.removeValue(forKey: id)
                switch entry {
                case .serving, nil: entries[id] = .ended
                case .served, .ended: break
                }
                return entry
            }
            switch entry {
            case .serving(let wait):
                wait.answer(.init(.failure(WireError(.cancelled, debugDetail: "the pull ended"))))
            case .served(let access):
                access?.release()
            case .ended, nil:
                break
            }
        case .offerEnded(_, .local, let token, _):
            let waits = entries.withLock { entries in
                entries.values.compactMap { entry -> Wait? in
                    if case .serving(let wait) = entry, wait.token == token { wait } else { nil }
                }
            }
            for wait in waits {
                wait.answer(.init(.failure(WireError(.itemOfferStale, debugDetail: "the offer ended"))))
            }
        case .offerReceived, .offerEnded, .offerRequested, .requestEnded, .pullAdvanced, .pullEnded, .serveAdvanced,
            .clipboardRefused:
            break
        }
    }
}
#endif
