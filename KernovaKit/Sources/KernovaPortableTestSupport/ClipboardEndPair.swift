#if canImport(Darwin) || os(Linux)
import DequeModule
import Foundation
import KernovaAgentCore
import KernovaClipboardItems
import KernovaLogging
import KernovaStaging
import KernovaTransferProgress
import KernovaWire

/// A host's ``ClipboardEnd`` and a guest's over two platform clipboards their test alone drives, joined by a
/// ``ClipboardWire`` whose messages cross only when the test delivers them: everything either end does runs as the
/// test steps it, and ``settle()`` waits until what a step set off has run. A pair that holds its steps also
/// lands each read of a clipboard and answers each offer's open only when the test says so.
@MainActor
public final class ClipboardEndPair<Clipboard: PairedClipboard> {
    public typealias Side = ClipboardWire.Side

    public let host: ClipboardEnd<ClipboardHost>
    let guest: ClipboardEnd<ClipboardGuest>
    private let hostClipboard: Clipboard
    private let guestClipboard: Clipboard
    /// Each end's clipboard as the end reads it, its reads held for the test.
    private let hostReads: HeldReadClipboard
    private let guestReads: HeldReadClipboard
    let work = ClipboardWireWork()
    /// The connection now; nil while the ends are unlinked.
    public private(set) var wire: ClipboardWire?
    /// Every event each end emitted, in order.
    public private(set) var events: [Side: [ClipboardEndEvent]] = [.host: [], .guest: []]
    /// How many reads of its clipboard each end began.
    private var readsBegun: [Side: Int] = [.host: 0, .guest: 0]
    private let holdsSteps: Bool
    private let staging: ProcessStagingRoot
    /// Names this pair's staging apart from every other pair's under the same root.
    private let stagingName = UUID().uuidString

    /// Two ends under `gate`, each allowed to offer, under `pasteCeiling`, over a fresh connection that comes up —
    /// once they ``settle()`` — after each side `copied` names holds that copy; holding each read's landing and each
    /// open's answer for the test when `holdsSteps`.
    public init(
        staging: ProcessStagingRoot, gate: ClipboardOfferGate, copied: [Side: String] = [:],
        holdsSteps: Bool = false, pasteCeiling: @escaping @Sendable () -> Int = { ClipboardPasteLimit.defaultBytes }
    ) {
        self.holdsSteps = holdsSteps
        self.staging = staging
        hostClipboard = Clipboard(label: "pair-host", staging: staging)
        guestClipboard = Clipboard(label: "pair-guest", staging: staging)
        hostReads = HeldReadClipboard(over: hostClipboard.clipboard, holdsReads: holdsSteps)
        guestReads = HeldReadClipboard(over: guestClipboard.clipboard, holdsReads: holdsSteps)
        host = ClipboardEnd(
            clipboard: hostReads, gate: gate, stagingLabel: Self.stagingLabel(.host, of: stagingName),
            stagingRoot: staging,
            pasteCeiling: pasteCeiling,
            reports: ClipboardEndReports(reporter: ClipboardTransferReporter(), peerName: { "guest" }),
            logger: pairLogger)
        guest = ClipboardEnd(
            clipboard: guestReads, gate: gate, stagingLabel: Self.stagingLabel(.guest, of: stagingName),
            stagingRoot: staging,
            pasteCeiling: pasteCeiling, logger: pairLogger)
        for reads in [hostReads, guestReads] {
            reads.readsChanged = { [work] in work.changed.notify() }
        }
        host.onEvent = { [weak self] in self?.heard($0, from: .host) }
        guest.onEvent = { [weak self] in self?.heard($0, from: .guest) }
        host.setMayOffer(true)
        guest.setMayOffer(true)
        for (side, name) in copied { copy(name, on: side) }
        linkUp()
    }

    /// `side`'s clipboard.
    public func clipboard(_ side: Side) -> Clipboard { side == .host ? hostClipboard : guestClipboard }

    private func reads(_ side: Side) -> HeldReadClipboard { side == .host ? hostReads : guestReads }

    // MARK: Steps

    /// `side`'s user copies the one-flavor item `name` names.
    func copy(_ name: String, on side: Side) {
        clipboard(side).copy(name)
    }

    /// Both clipboards tell their observers what changed, the host's first.
    public func poll() {
        hostClipboard.notifyChange()
        guestClipboard.notifyChange()
    }

    func setGate(_ gate: ClipboardOfferGate, on side: Side) {
        switch side {
        case .host: host.setGate(gate)
        case .guest: guest.setGate(gate)
        }
    }

    /// Whether the guest may offer: its session owns the console.
    func setGuestMayOffer(_ mayOffer: Bool) {
        guest.setMayOffer(mayOffer)
    }

    /// The oldest read of `side`'s clipboard waiting to land lands; false when none waits.
    @discardableResult
    func landRead(on side: Side) -> Bool {
        reads(side).landOldestRead()
    }

    /// How many reads of `side`'s clipboard wait to land.
    func heldReads(on side: Side) -> Int { reads(side).heldReadCount }

    /// `side` pastes the first flavor its publication of the far side's offer promises, the bytes it gets back; nil
    /// when nothing is published, or the paste got nothing.
    func paste(on side: Side) async throws -> Data? {
        try await clipboard(side).paste()
    }

    /// A fresh connection carries the clipboard on both ends, once they ``settle()``.
    func linkUp() {
        let host = host
        let guest = guest
        // Weak: each end holds the wire through its link.
        let wire = ClipboardWire(
            work: work, holdsOpens: holdsSteps,
            deliver: { [weak host, weak guest] side, event, wire in
                switch side {
                case .host: host?.deliver(event, on: wire.hostLink)
                case .guest: guest?.deliver(event, on: wire.guestLink)
                }
            },
            content: { [weak host, weak guest] side, id, request in
                (side == .host ? host?.content(id, request) : guest?.content(id, request))
                    ?? .failure(WireError(.cancelled, debugDetail: "the end is gone"))
            })
        self.wire = wire
        host.linkChanged(wire.hostLink)
        guest.linkChanged(wire.guestLink)
        work.mark()
    }

    /// The connection ends on both ends, once they ``settle()``.
    public func linkDown() {
        wire?.cut()
        wire = nil
        host.linkChanged(nil)
        guest.linkChanged(nil)
        work.mark()
    }

    /// Suspends until nothing a step set off is still to run: no read of either clipboard in flight but one waiting
    /// to land, and no event or completion the wire handed an end still queued.
    public func settle() async throws {
        try await work.changed.wait {
            self.work.isIdle
                && Side.allCases.allSatisfy { side in
                    let reads = self.reads(side)
                    return reads.readsReachedLanding == self.readsBegun[side] && reads.landingsDone
                }
        }
    }

    // MARK: What the test sees

    /// What `side`'s clipboard holds.
    func holding(_ side: Side) -> PairedClipboardHolding {
        clipboard(side).holding
    }

    /// The label `side`'s end stages under, in the pair named `name`.
    private static func stagingLabel(_ side: Side, of name: String) -> String {
        "pair-\(side == .host ? "host" : "guest")-\(name)"
    }

    /// Whether `side`'s end holds nothing in staging of what its pulls of the far side's offers landed, once the
    /// removals under way have run: an end removes a landing off the main actor. False when one is still there at the
    /// wait's backstop.
    func landingsGo(on side: Side, fileID: String = #fileID, line: Int = #line) async -> Bool {
        let backstop = Backstop("an end's landings to leave staging", fileID: fileID, line: line)
        while !landings(on: side).isEmpty {
            guard !backstop.expired else { return false }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        return true
    }

    /// What `side`'s end holds in staging now: the directory of each landing of the far side's offers.
    func landings(on side: Side) -> [String] {
        let root = staging.url.appendingPathComponent(Self.stagingLabel(side, of: stagingName), isDirectory: true)
        let manager = FileManager.default
        return ((try? manager.contentsOfDirectory(atPath: root.path)) ?? []).flatMap {
            (try? manager.contentsOfDirectory(atPath: root.appendingPathComponent($0).path)) ?? []
        }
    }

    /// The copy `offer` carries, by its name.
    public static func name(of offer: [OfferedItem]) -> String {
        offer.flatMap(\.representations).map { Clipboard.copyName(of: $0.type) }.joined(separator: "+")
    }

    private func heard(_ event: ClipboardEndEvent, from side: Side) {
        events[side, default: []].append(event)
        if case .readBegan = event { readsBegun[side, default: 0] += 1 }
        work.changed.notify()
    }
}

private let pairLogger = KernovaLogger(subsystem: "app.kernova.tests", category: "ClipboardEndPair")

/// A platform clipboard whose test decides when each read an end makes of it lands: a read waits, once the platform
/// clipboard has read it, until ``landOldestRead()`` lets it land, so what happens between a read's start and its end
/// rests on the test's steps alone.
@MainActor
private final class HeldReadClipboard: PlatformClipboard {
    private let clipboard: any PlatformClipboard
    /// Whether each read waits for ``landOldestRead()``; off, every read lands as soon as it has read.
    private let holdsReads: Bool
    /// Hears each read reaching its landing, held or not, and each held read landing.
    var readsChanged: (@MainActor () -> Void)?
    /// How many reads reached their landing, held or not.
    private(set) var readsReachedLanding = 0
    private var heldReads: Deque<CheckedContinuation<Void, Never>> = []
    private var landing = 0

    /// `clipboard`, its reads held when `holdsReads`.
    init(over clipboard: any PlatformClipboard, holdsReads: Bool) {
        self.clipboard = clipboard
        self.holdsReads = holdsReads
    }

    /// Whether every read let land has landed: its end has run its landing, which follows in the same main-actor
    /// turn as ``readsChanged`` hears it.
    var landingsDone: Bool { landing == 0 }

    /// How many reads wait to land.
    var heldReadCount: Int { heldReads.count }

    /// Lets the oldest read waiting to land land; false when none waits.
    @discardableResult
    func landOldestRead() -> Bool {
        guard !heldReads.isEmpty else { return false }
        landing += 1
        heldReads.removeFirst().resume()
        return true
    }

    func read() async -> ClipboardReading {
        let reading = await clipboard.read()
        readsReachedLanding += 1
        readsChanged?()
        guard holdsReads else { return reading }
        await withCheckedContinuation { heldReads.append($0) }
        landing -= 1
        readsChanged?()
        return reading
    }

    var vocabulary: any ClipboardTypeVocabulary { clipboard.vocabulary }
    var generation: ClipboardGeneration { clipboard.generation }
    var holdsOwnWrite: Bool { clipboard.holdsOwnWrite }
    var glance: ClipboardGlance { clipboard.glance }

    var onAskRefused: (@MainActor () -> Void)? {
        get { clipboard.onAskRefused }
        set { clipboard.onAskRefused = newValue }
    }

    func observe(_ changed: @escaping @MainActor () -> Void) -> any ClipboardObservation {
        clipboard.observe(changed)
    }

    func publish(_ publication: ClipboardPublication, released: @escaping @MainActor @Sendable () -> Void) -> Bool {
        clipboard.publish(publication, released: released)
    }

    func retract(servingOffer token: Data, withdrawing withdrawal: ClipboardWithdrawal) -> ClipboardRetraction? {
        clipboard.retract(servingOffer: token, withdrawing: withdrawal)
    }
}
#endif
