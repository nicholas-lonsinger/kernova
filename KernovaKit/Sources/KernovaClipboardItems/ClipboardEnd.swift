#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaAgentCore
import KernovaAgentRuntime
import KernovaLogging
import KernovaStaging
import KernovaSynchronization
import KernovaWire

/// One side's whole clipboard over the agent connection, the same at the host and a guest agent: its platform's
/// clipboard, which it reads to offer and publishes the far side's offers on, and the exchange carrying both sides'
/// offers.
///
/// What crosses is always a live offer, read as metadata, each flavor pulled once a consumer of the receiving side's
/// clipboard asks for it. The gate decides only when this side offers (``ClipboardOfferGate``): every read that offers
/// starts from a trigger the gate admits — a copy the poll saw, this side's command, or the host's request — and from
/// there every offer is the same. An offer lives while the clipboard it was read from holds what it was read from, so
/// a later copy withdraws it in either gate, and the far side retracts its publication; a copy over the far side's
/// publication lets the far side's offer go. Changing the gate ends every offer of either side's this end sent or
/// took, and so does the connection's end; nothing is sent again when either returns.
@MainActor
public final class ClipboardEnd<Role: ClipboardEndRole> {
    /// Hears what this end does, once the end has raised or reported the refusal it carries.
    public var onEvent: ((ClipboardEndEvent) -> Void)?

    private let clipboard: any PlatformClipboard
    private let exchange: ClipboardItemExchange
    nonisolated private let inbox = MainActorInbox()
    private let reports: Role.Reports
    private let logger: KernovaLogger
    private var mayOffer = false
    /// The connection that carries the clipboard now, whose item calls the exchange makes.
    private var link: Role.Link?

    /// The poll for copies, which exists exactly while a connection carries the clipboard, the gate is
    /// ``ClipboardOfferGate/everyCopy`` and this side may offer: what every setter of those rebuilds.
    private var poll: Poll?
    private var read: Read?
    private var nextRead = 0
    /// The far side's offer this end published, or held back over the paste ceiling, while it is this end's
    /// clipboard.
    private var published: Publication?
    private var nextPublication = 0

    private struct Poll {
        let observation: any ClipboardObservation
        /// The generation the poll is done with: one it read and found standing when the read landed, this end's
        /// own write, or the one it started at.
        var settled: ClipboardGeneration
    }

    private enum Trigger {
        case copy
        case command
        case request(ClipboardItemExchange.OfferRequest)

        var reported: ClipboardOfferTrigger {
            switch self {
            case .copy: .copy
            case .command: .command
            case .request: .request
            }
        }
    }

    /// The one read of the clipboard in flight, of the clipboard as it stood at `generation`.
    private struct Read {
        let id: Int
        let trigger: Trigger
        let generation: ClipboardGeneration
    }

    private struct Publication {
        let remote: ClipboardRemoteOffer
        /// Tells this publication from a later one of the same offer.
        let id: Int
        /// The room it was cut within (``ClipboardRemoteOffer/pasteRoom``), and what
        /// ``ClipboardEnd/pasteCeilingChanged()`` publishes it again over: this end's write with its files left out,
        /// or, when nothing was published, the clipboard at `unwritten`, the generation it stood at then.
        var cut: (room: UInt64, unwritten: ClipboardGeneration?)?
    }

    /// An end over `clipboard` offering as `gate` says, landing the far side's representations in clipboard staging
    /// labelled `stagingLabel` under `stagingRoot`, under the paste ceiling `pasteCeiling` reads each time it is
    /// needed, reporting on `reports`. It offers nothing until a connection carries the clipboard and it may offer.
    private init(
        clipboard: any PlatformClipboard, gate: ClipboardOfferGate, stagingLabel: String,
        stagingRoot: ProcessStagingRoot, pasteCeiling: @escaping @Sendable () -> Int,
        reportingOn reports: Role.Reports, logger: KernovaLogger
    ) {
        self.clipboard = clipboard
        self.reports = reports
        self.logger = logger
        exchange = ClipboardItemExchange(
            side: Role.side, gate: gate, stagingLabel: stagingLabel, stagingRoot: stagingRoot,
            pasteCeiling: pasteCeiling, reports: Role.runReports(reports), inbox: inbox, logger: logger)
        exchange.onRemoteOffer = { [weak self] in self?.publish($0) }
        exchange.onRemoteOfferEnded = { [weak self] in self?.remoteEnded($0, $1) }
        exchange.holdsUnsentCopy = { [weak self] in self?.holdsUnsentCopy ?? false }
        exchange.onCrossingRefused = { [weak self] in self?.polled() }
        exchange.onOfferRequested = { [weak self] in self?.requested($0) }
        exchange.onRequestRefused = { [weak self] in self?.emit(.requestRefused($0)) }
        exchange.onServed = { [weak self] in self?.emit(.served) }
        exchange.onLanded = { [weak self] in self?.emit(.landed) }
        exchange.onRefusalTold = { [weak self] in self?.emit(.refusalTold($0)) }
        clipboard.onAskRefused = { [weak self] in self?.emit(.askRefused) }
    }

    /// When this side offers.
    public var gate: ClipboardOfferGate { exchange.gate }

    // MARK: Inputs

    /// Runs over `link` from now on, or over nothing: everything the connection before carried ends — the read in
    /// flight, both sides' offers, this end's publication of the far side's, retracted as at a link's end — and the
    /// new one is offered only what is copied after it.
    func setLink(_ link: Role.Link?) {
        voidRead(refusing: WireError(.cancelled, debugDetail: "the connection left"))
        self.link = link
        exchange.setLink(link.map { Role.itemCalls($0) })
        rearmPoll()
        emit(.linkChanged(connected: link != nil))
    }

    /// Offers as `gate` says from now on. A change ends what either side's offers carried: the read in flight,
    /// this side's offer and the far side's — this end's publication of it retracted as at a link's end — and any
    /// request either side has open; turning passthrough on offers only what is copied after.
    public func setGate(_ gate: ClipboardOfferGate) {
        guard gate != exchange.gate else { return }
        logger.log(
            .notice,
            "The clipboard is offered \(gate == .everyCopy ? "at every copy" : "on command", privacy: .public) from now on"
        )
        voidRead(refusing: WireError(.disabledByPolicy))
        exchange.setGate(gate)
        rearmPoll()
    }

    /// Whether this side may offer — a guest's, while its session owns the console; the host may always. Losing it
    /// withdraws this side's offer `CAPABILITY_WITHDRAWN`; regaining it offers only what is copied after.
    public func setMayOffer(_ mayOffer: Bool) {
        guard mayOffer != self.mayOffer else { return }
        self.mayOffer = mayOffer
        if !mayOffer {
            voidRead(refusing: WireError(.clipboardNothingToCopy))
            exchange.withdrawLocal(.mayNotOffer)
        }
        rearmPoll()
    }

    /// The paste ceiling may have risen: the far side's offer a lower one cut is published again, within the room it
    /// has now, while it is still this end's clipboard and nothing has replaced what the clipboard held since.
    public func pasteCeilingChanged() {
        guard let published, let cut = published.cut, published.remote.pasteRoom.bytes > cut.room,
            cut.unwritten.map({ clipboard.generation == $0 }) ?? clipboard.holdsOwnWrite
        else { return }
        logger.log(.notice, "The paste ceiling rose: the far side's clipboard it cut is written again")
        publish(published.remote)
    }

    // MARK: The connection, from any thread

    /// ``setLink(_:)``, in order with the events sent before and after it.
    nonisolated public func linkChanged(_ link: Role.Link?) {
        inbox.send { [weak self] in self?.setLink(link) }
    }

    /// Hands `event`, of the connection `link` names, to this end: a pull's progress and end are handled at once,
    /// where they arrive, so a paste waiting on a pull never needs the main actor.
    nonisolated public func deliver(_ event: ItemTransferEvent, on link: Role.Link) {
        exchange.deliver(event, on: Role.itemCalls(link))
    }

    /// The far side's policy: ``setGate(_:)`` with `gate`, then — when `ceilingChanged` — ``pasteCeilingChanged()``,
    /// in order with the events sent before and after it.
    nonisolated func policyChanged(gate: ClipboardOfferGate, ceilingChanged: Bool) {
        inbox.send { [weak self] in
            guard let self else { return }
            setGate(gate)
            if ceilingChanged { pasteCeilingChanged() }
        }
    }

    /// The content of the representation of this side's offer that pull `id`'s `request` pulls
    /// (``ClipboardItemExchange/content(_:_:)``), never asked on the main thread.
    nonisolated public func content(_ id: ItemPullID, _ request: PullRequest) -> Result<ItemContent, WireError> {
        exchange.content(id, request)
    }

    // MARK: Offering

    /// Polls for copies from the clipboard's generation now while a connection carries the clipboard, the gate is
    /// ``ClipboardOfferGate/everyCopy`` and this side may offer, and not otherwise.
    private func rearmPoll() {
        poll = nil
        guard link != nil, exchange.gate == .everyCopy, mayOffer else { return }
        poll = Poll(
            observation: clipboard.observe { [weak self] in self?.polled() }, settled: clipboard.generation)
    }

    /// A poll: a change the poll is not done with, and not being read, is read and offered.
    private func polled() {
        guard let poll else { return }
        let current = clipboard.generation
        guard !clipboard.holdsOwnWrite else {
            self.poll?.settled = current
            return
        }
        guard current != poll.settled, read?.generation != current else { return }
        readAndOffer(.copy)
    }

    /// Whether the clipboard holds a copy of the user's the poll is not done with — read now, or not read yet —
    /// which a far-side offer made meanwhile crosses and loses to.
    private var holdsUnsentCopy: Bool {
        guard let poll else { return false }
        return clipboard.generation != poll.settled && !clipboard.holdsOwnWrite && clipboard.glance.mayOfferSomething
    }

    /// The host asks for this side's clipboard: read and offered, unless this side may not offer.
    private func requested(_ request: ClipboardItemExchange.OfferRequest) {
        guard mayOffer else {
            exchange.refuseRequest(request, WireError(.clipboardNothingToCopy))
            return emit(.notAdmitted(.request))
        }
        readAndOffer(.request(request))
    }

    /// Reads the clipboard as it stands and offers it, for a trigger the gate admits: the one way this end reads
    /// its clipboard to offer it. A newer read replaces the one in flight.
    private func readAndOffer(_ trigger: Trigger) {
        switch (exchange.gate, trigger) {
        case (.everyCopy, .copy), (.onCommand, .command), (.onCommand, .request):
            break
        case (.onCommand, .copy):
            return
        case (.everyCopy, .command):
            return emit(.notAdmitted(.command))
        case (.everyCopy, .request(let request)):
            exchange.refuseRequest(request, WireError(.disabledByPolicy))
            return emit(.notAdmitted(.request))
        }
        voidRead(refusing: WireError(.itemOfferReplaced, debugDetail: "a newer read replaced it"))
        let id = nextRead
        nextRead += 1
        read = Read(id: id, trigger: trigger, generation: clipboard.generation)
        emit(.readBegan(trigger.reported))
        let clipboard = clipboard
        Task { @MainActor [weak self] in
            let reading = await clipboard.read()
            self?.landed(reading, of: id)
        }
    }

    /// Read `id` landed with `reading`. One the clipboard outran is dropped: the poll reads what replaced it, and
    /// a command or request, which offers the clipboard as it stands, reads again.
    private func landed(_ reading: ClipboardReading, of id: Int) {
        guard let read, read.id == id else { return }
        self.read = nil
        let trigger = read.trigger.reported
        guard clipboard.generation == read.generation else {
            emit(.readEnded(trigger, .superseded))
            if case .copy = read.trigger { return }
            return readAndOffer(read.trigger)
        }
        if case .copy = read.trigger { poll?.settled = read.generation }
        let request: ClipboardItemExchange.OfferRequest? =
            if case .request(let request) = read.trigger { request } else { nil }
        let holding: ClipboardHolding
        switch reading {
        case .ownPublication:
            if let request { exchange.refuseRequest(request, WireError(.clipboardAlreadyHeld)) }
            return emit(.readEnded(trigger, .heldByFarSide))
        case .unanswered:
            if let request { exchange.refuseRequest(request, WireError(.readFailed)) }
            return emit(.readEnded(trigger, .unreadable))
        case .holds(let held):
            holding = held
        }
        switch ClipboardOfferComposer.copy(of: holding, vocabulary: clipboard.vocabulary) {
        case .offer(let offer, let lost):
            let offered = exchange.offer(offer, answering: request)
            emit(.readEnded(trigger, offered ? .offered(skipped: lost.count) : .superseded))
        case .empty, .suppressed:
            if let request { exchange.refuseRequest(request, WireError(.clipboardNothingToCopy)) }
            emit(.readEnded(trigger, .nothingToCopy))
        case .nothingOfferable(let lost) where lost.isEmpty:
            if let request { exchange.refuseRequest(request, WireError(.clipboardNothingToCopy)) }
            emit(.readEnded(trigger, .nothingCarriable))
        case .nothingOfferable:
            if let request { exchange.refuseRequest(request, WireError(.readFailed)) }
            emit(.readEnded(trigger, .unreadable))
        }
    }

    /// Ends the read in flight, offering nothing of what it lands; the request it answers is refused with `error`.
    private func voidRead(refusing error: WireError) {
        guard let read else { return }
        self.read = nil
        if case .request(let request) = read.trigger { exchange.refuseRequest(request, error) }
        emit(.readEnded(read.trigger.reported, .superseded))
    }

    // MARK: The far side's offer

    /// Publishes the far side's offer on the clipboard, promised, within the room its pulls may still land, as
    /// ``ClipboardPromisePolicy/plan(_:offer:concealed:puller:room:vocabulary:)`` decides: files over it are left
    /// out, and an offer of nothing else is not published but held, for a raised ceiling to publish. The offer is let
    /// go once its publication no longer stands — a copy over it, or a later publication — or at once when nothing
    /// of it can be published; it keeps what its pulls landed until then (``ClipboardRemoteOffer/published()``).
    private func publish(_ remote: ClipboardRemoteOffer) {
        let id = nextPublication
        nextPublication += 1
        published = Publication(remote: remote, id: id)
        let room = remote.pasteRoom
        let ceiling = Int(clamping: room.ceiling)
        let roomBytes = Int(clamping: room.bytes)
        let outcome: ClipboardOfferPublishOutcome
        switch ClipboardPromisePolicy.plan(
            remote.items, offer: remote.token, concealed: remote.concealed, puller: remote, room: roomBytes,
            vocabulary: clipboard.vocabulary)
        {
        case .tooLarge:
            logger.log(
                .notice, "An offer's files are over the \(ceiling, privacy: .public)-byte paste ceiling: not written")
            outcome = .tooLarge(limitBytes: ceiling)
        case .nothingToPublish:
            logger.log(.notice, "An offer promises nothing this clipboard carries: not written")
            outcome = .nothingToWrite
        case .filesNotPublished(let publication, let count, let absence):
            logger.log(
                .notice,
                "An offer's \(count, privacy: .public) file(s) are left out: this clipboard publishes no files (\(String(describing: absence), privacy: .public))"
            )
            if let publication {
                outcome =
                    write(publication, of: remote, id: id)
                    ? .filesNotPublished(count: count, absence, written: true) : .writeFailed
            } else {
                outcome = .filesNotPublished(count: count, absence, written: false)
            }
        case .publish(let publication, let filesLeftOut):
            if !write(publication, of: remote, id: id) {
                outcome = .writeFailed
            } else if filesLeftOut > 0 {
                logger.log(
                    .notice,
                    "An offer's \(filesLeftOut, privacy: .public) file(s) are over the \(roomBytes, privacy: .public) bytes it may still land under the \(ceiling, privacy: .public)-byte paste ceiling: written without them"
                )
                outcome = .writtenWithoutFiles(count: filesLeftOut, limitBytes: ceiling)
            } else {
                outcome = .written
            }
        }
        switch outcome {
        case .written, .filesNotPublished(_, _, written: true):
            break
        case .writtenWithoutFiles:
            published?.cut = (room.bytes, nil)
        case .tooLarge:
            published?.cut = (room.bytes, clipboard.generation)
        case .nothingToWrite, .writeFailed, .filesNotPublished(_, _, written: false):
            published = nil
            exchange.release(remote)
        }
        emit(.published(outcome))
    }

    /// Writes publication `id`, `publication` of `remote`, on the clipboard, the offer counting it as standing until
    /// the clipboard holds nothing of it. False when the platform refused it.
    private func write(_ publication: ClipboardPublication, of remote: ClipboardRemoteOffer, id: Int) -> Bool {
        remote.published()
        let written = clipboard.publish(
            publication,
            released: { [weak self] in
                remote.publicationEnded()
                self?.publicationEnded(id)
            })
        if !written { remote.publicationEnded() }
        return written
    }

    /// Publication `id` no longer stands: its offer is let go, unless a later publication of it replaced it.
    private func publicationEnded(_ id: Int) {
        guard let published, published.id == id else { return }
        self.published = nil
        exchange.release(published.remote)
    }

    /// The far side's offer stopped being this end's clipboard: a publication of it that still stands is retracted —
    /// every flavor when the far side withdrew it or a paste of it was cancelled here, since nothing more of it can be
    /// pulled, and what no paste had when the link or the setting ended it, since the far side may hold it still.
    /// This side's own copy replacing it replaced the publication already.
    private func remoteEnded(_ remote: ClipboardRemoteOffer, _ ending: ClipboardItemExchange.RemoteEnding) {
        if published?.remote === remote { published = nil }
        let withdrawal: ClipboardWithdrawal
        switch ending {
        case .superseded: return
        case .linkLost, .settingChanged: withdrawal = .unread
        case .byFarSide, .cancelledHere: withdrawal = .everyPromise
        }
        guard let retraction = clipboard.retract(servingOffer: remote.token, withdrawing: withdrawal) else { return }
        emit(.retracted(retraction, ending))
    }

    /// Raises what `event` carries as this end's role does, then hands it to ``onEvent``.
    private func emit(_ event: ClipboardEndEvent) {
        Role.raise(event, over: link, reports: reports, logger: logger)
        onEvent?(event)
    }
}

extension ClipboardEnd where Role == ClipboardGuest {
    /// A guest's end over `clipboard` offering as `gate` says, landing the host's representations in clipboard staging
    /// labelled `stagingLabel` under `stagingRoot`, under the paste ceiling `pasteCeiling` reads each time it is
    /// needed. It shows nothing of a transfer: the Mac does. It offers nothing until a connection carries the
    /// clipboard and it may offer.
    public convenience init(
        clipboard: any PlatformClipboard, gate: ClipboardOfferGate, stagingLabel: String,
        stagingRoot: ProcessStagingRoot, pasteCeiling: @escaping @Sendable () -> Int, logger: KernovaLogger
    ) {
        self.init(
            clipboard: clipboard, gate: gate, stagingLabel: stagingLabel, stagingRoot: stagingRoot,
            pasteCeiling: pasteCeiling, reportingOn: (), logger: logger)
    }
}

extension ClipboardEnd where Role == ClipboardHost {
    /// The host's end over `clipboard` offering as `gate` says, landing the guest's representations in clipboard
    /// staging labelled `stagingLabel` under `stagingRoot`, under the paste ceiling `pasteCeiling` reads each time it
    /// is needed, reporting on `reports` the runs of its pastes' pulls and of the guest's pulls of its offers, and
    /// every refusal. It offers nothing until a connection carries the clipboard and it may offer.
    public convenience init(
        clipboard: any PlatformClipboard, gate: ClipboardOfferGate, stagingLabel: String,
        stagingRoot: ProcessStagingRoot, pasteCeiling: @escaping @Sendable () -> Int, reports: ClipboardEndReports,
        logger: KernovaLogger
    ) {
        self.init(
            clipboard: clipboard, gate: gate, stagingLabel: stagingLabel, stagingRoot: stagingRoot,
            pasteCeiling: pasteCeiling, reportingOn: reports, logger: logger)
    }

    /// "Copy to Guest": offers the Mac's clipboard as it stands now, while the gate is
    /// ``ClipboardOfferGate/onCommand``.
    public func offerOnCommand() {
        readAndOffer(.command)
    }

    /// "Copy to Mac": asks the guest to offer its clipboard as it stands now. Its offer answering the request is
    /// taken unless, first, the Mac's clipboard was offered — the Mac's wins — the gate changed, or a later request
    /// replaced this one before the answer arrived whole. Any other request whose answer is not taken — refused,
    /// its answer lost before it was taken, or with no connection to ask over — is heard once as
    /// ``ClipboardEndEvent/requestRefused(_:)``.
    public func requestOffer() {
        guard let link else {
            let unconnected = WireError(.cancelled, debugDetail: "no connection carries the clipboard")
            return emit(.requestRefused(.failed(unconnected)))
        }
        exchange.requestOffer(on: link)
    }
}
#endif
