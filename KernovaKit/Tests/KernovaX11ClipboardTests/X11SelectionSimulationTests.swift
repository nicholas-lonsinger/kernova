#if canImport(Darwin) || os(Linux)
import Foundation
import KernovaX11Clipboard
import Testing

/// ``X11SelectionEngine`` against a model X server, a model of GNOME's Mutter and model consumers — fakes of what Kernova
/// does not own, the consumers and Mutter speaking ICCCM §2.7.2's `INCR`, or, where a scenario's ``Budget/owner`` says,
/// the client that copies answering `INCR` as xclip's or xsel's source does — through every interleaving, up to each
/// scenario's bound, of another client's owner change — Mutter's, or an X11 application's with a window of its own —
/// this client's publish, retract and close, a consumer's request
/// and death, and a read, serve and abandonment of another client's holding, with every packet, request, chunk and
/// deletion crossing in its own step. At every step:
/// - (a) bytes served are the bytes of the holding the read found, chunk by chunk, within the serve's ceiling, or the
///   serve fails, too large only when they are over it; bytes answering a consumer are the bytes of the publication it
///   asked, whole when its `INCR` transfer ends;
/// - (c) no read reports this client's own publication, or GNOME's copy of it, as another client's holding, and none
///   of the drag selection reports a holding of an application's;
/// - (d) an own write moves the generation by one and is what the own generation names; nothing else moves the own
///   generation, and the generation moves only at a replacement another client made after this client's start, read
///   since the last move;
/// - (e) no owner finds the window it answers into gone: none this client asked from is destroyed before its owner
///   answered, or, answered with `INCR`, before its chunk of no bytes was read;
/// - (f) a consumer's chunk is written only once it deleted the one before, and a serve's only once it took the one
///   before;
/// - (g) every chunk a consumer is sent is at least ``X11IncrementalChunks/chunkBytes`` — so over the 262,144 bytes at
///   which mutter#5158 can strand a paste — and no more than one request carries;
/// - (h) the engine reports itself closed only once no transfer with a live other side is in flight, or once the close
///   is ``Simulation/deadlines``' closing ticks old;
/// - (i) no answer of this client's writes into a consumer's property once the consumer's latest request there went to
///   another owner;
/// and wherever nothing is in flight:
/// - (b) a read reports what the server's owner holds, no read or serve is left waiting, no `INCR` transfer either way
///   is left standing, and a close has ended; and when another client's change is the server's latest, the generation
///   moved after this client read it;
/// - (j) once a close is as old as its deadline, it ends with Mutter and the consumers silent from then on, though
///   Mutter's `INCR` answers were draining when it came; and where a consumer or Mutter has stalled, once the clock has
///   passed every deadline: the engine waits on nothing, no read or serve waits, a close has ended, and Mutter,
///   answering late, finds its windows and is read to its end.
@Suite("X11 selection simulation")
struct X11SelectionSimulationTests {
    @Test(
        "A serve racing another client's copies serves the holding it was read from, or fails",
        arguments: [
            Budget(copies: [.text, .text], reads: 1, serves: 1),
            Budget(copies: [.text, .image], reads: 1, serves: 1),
            Budget(copies: [.reassert], reads: 1, serves: 1),
            Budget(copies: [.largeImage, .text], reads: 1, serves: 1),
            // A drag's selection: the engine holds whichever it is built with.
            Budget(selection: .drag, copies: [.text, .text], reads: 1, serves: 1),
        ])
    func servesRaceCopies(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }

    @Test(
        "A drag held by an application's client is never read, and one held by the window manager's is",
        arguments: [
            Budget(selection: .drag, copies: [.application, .text], reads: 2, serves: 1),
            Budget(selection: .drag, copies: [.text, .application], reads: 1, serves: 1),
            Budget(selection: .drag, copies: [.application], reads: 1, fromStart: true),
        ])
    func dragHolders(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }

    @Test(
        "Publishing and retracting racing another client's copy and a consumer keep the model the server's",
        arguments: [
            Budget(copies: [.text], publishes: 2, retracts: 1, asks: 1),
            Budget(copies: [.text], publishes: 1, retracts: 1, asks: 1, reads: 1),
            Budget(copies: [.text, .text], publishes: 1, reads: 1),
        ])
    func ownWritesRaceCopies(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }

    @Test(
        "Copies, writes and reads racing this client's start find the holder the server has",
        arguments: [
            Budget(copies: [.text], publishes: 1, reads: 1, fromStart: true),
            Budget(copies: [.text], publishes: 1, retracts: 1, fromStart: true),
        ])
    func startRaces(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }

    @Test(
        "A lock's empty text and an image copy are read as the server holds them",
        arguments: [
            Budget(copies: [.emptyText, .image], reads: 2, serves: 1),
            Budget(copies: [.emptyText], publishes: 1, reads: 1),
        ])
    func emptyTextAndImages(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }

    @Test(
        "A consumer's ask of more than one request carries is streamed whole by INCR through whatever races it",
        arguments: [
            Budget(publishes: 1, asks: 1, publicationBytes: Budget.leastAnswerLimit),
            Budget(copies: [.text], publishes: 1, retracts: 1, asks: 1, publicationBytes: 2 * Budget.chunk + 1),
            Budget(publishes: 2, asks: 1, publicationBytes: 3 * Budget.chunk - 1),
            Budget(publishes: 1, asks: 1, consumerDeaths: 1, publicationBytes: 2 * Budget.chunk),
            Budget(publishes: 1, asks: 1, closes: 1, publicationBytes: 2 * Budget.chunk + 1),
            Budget(publishes: 1, asks: 2, publicationBytes: 2 * Budget.chunk),
        ])
    func streamsAnswers(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }

    @Test(
        "An owner's INCR answer is read to its end, its chunks served within the ceiling or discarded",
        arguments: [
            Budget(copies: [.largeImage], reads: 1, serves: 2),
            Budget(copies: [.largeImage, .text], reads: 1, serves: 1, abandons: 1),
            Budget(copies: [.largeText], reads: 1),
            Budget(copies: [.largeImage], reads: 1, serves: 1, serveCeiling: 5),
            Budget(copies: [.largeImage], reads: 1, serves: 1, serveCeiling: 4),
            Budget(copies: [.largeImage], reads: 1, serves: 1, serveCeiling: 1),
            Budget(copies: [.largeImage], reads: 1, serves: 1, closes: 1),
        ])
    func readsIncrementalAnswers(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }

    @Test(
        "An X11 owner's INCR answer is read and served whole as xclip and xsel answer, two transfers at once included",
        arguments: [
            Budget(owner: .xclip, copies: [.largeText], reads: 1),
            Budget(owner: .xclip, copies: [.largeText], reads: 1, mutterStalls: 1),
            Budget(owner: .xsel, copies: [.largeImage], reads: 1, serves: 2),
        ])
    func readsOtherOwners(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }

    @Test(
        "A consumer that gives an INCR transfer up and asks again into its property gets only the new answer's bytes",
        arguments: [
            Budget(publishes: 1, asks: 1, reasks: 1, publicationBytes: 2 * Budget.chunk + 1),
            Budget(copies: [.text], publishes: 1, asks: 1, reasks: 1, publicationBytes: 2 * Budget.chunk + 1),
        ])
    func reasksIntoTheSameProperty(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }

    @Test(
        "A consumer or an owner that stalls is given up at the deadline, and a close ends at its own",
        arguments: [
            Budget(publishes: 1, asks: 1, consumerStalls: 1, ticks: 2, publicationBytes: 2 * Budget.chunk),
            Budget(publishes: 1, asks: 1, closes: 1, consumerStalls: 1, ticks: 1, publicationBytes: 2 * Budget.chunk),
            Budget(copies: [.text], reads: 1, mutterStalls: 1, ticks: 2),
            Budget(copies: [.largeImage], reads: 1, serves: 1, mutterStalls: 1, ticks: 2),
            Budget(copies: [.largeImage], reads: 1, serves: 1, closes: 1, mutterStalls: 1, ticks: 1),
            Budget(copies: [.largeImage], reads: 1, serves: 1, closes: 1, ticks: 1),
            Budget(copies: [.largeImage], reads: 1, closes: 1, ticks: 1),
        ])
    func deadlines(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }
}

// MARK: - The bound

/// What a scenario may do, each at most this often, in any order with everything else.
struct Budget: Hashable, Sendable, CustomTestStringConvertible {
    /// ``X11IncrementalChunks/chunkBytes``.
    static let chunk = X11IncrementalChunks.chunkBytes
    /// The longest request the scenarios whose publications go by `INCR` take: the least the engine takes, so two
    /// chunks carry them.
    static let leastMaximumRequestBytes = 2 * chunk - 1 + 28
    /// The most bytes one property answers with on such a server.
    static let leastAnswerLimit = leastMaximumRequestBytes - 28

    /// The selection the engine holds and the server's model changes.
    var selection = X11Selection.clipboard
    /// How the client that copies answers by `INCR`.
    var owner = Owner.mutter
    /// Mutter's owner changes, in order.
    var copies: [Copy] = []
    var publishes = 0
    var retracts = 0
    /// Consumers' requests of this client's publication.
    var asks = 0
    var reads = 0
    /// Serves of the latest holding a read found.
    var serves = 0
    /// Abandonments of the latest serve waiting.
    var abandons = 0
    var closes = 0
    /// Deaths of a consumer whose answer streams.
    var consumerDeaths = 0
    /// A consumer whose answer streams, with nothing of its own in flight, gives it up and asks again into the same
    /// window and property, of whoever owns the selection then.
    var reasks = 0
    /// A consumer whose answer streams stops reading it for good.
    var consumerStalls = 0
    /// Mutter stops answering and writing chunks.
    var mutterStalls = 0
    /// Ticks of the clock, each where nothing but a stalled consumer or Mutter is left to move.
    var ticks = 0
    /// How many bytes each publication's pull brings, a pattern of the publication's own; a short text when nil.
    var publicationBytes: Int?
    /// The most bytes a serve keeps.
    var serveCeiling = Int.max
    /// Whether the steps interleave with this client's start; otherwise they begin once it has resolved who holds
    /// the selection.
    var fromStart = false

    /// The longest request the server takes: Xwayland's, or the least the engine takes for a scenario whose
    /// publications go by `INCR`.
    var maximumRequestBytes: Int { publicationBytes == nil ? 16_777_212 : Self.leastMaximumRequestBytes }

    var testDescription: String {
        "\(selection == .clipboard ? "" : "drag, ")\(owner == .mutter ? "" : "\(owner.rawValue), ")"
            + "\(fromStart ? "from the start, " : "")"
            + "copies \(copies.map(\.rawValue)), \(publishes) publish, \(retracts) retract, "
            + "\(asks) ask, \(reads) read, \(serves) serve, \(abandons) abandon, \(closes) close, "
            + "\(consumerDeaths) death\(publicationBytes.map { ", publications of \($0) bytes" } ?? "")"
            + (serveCeiling == .max ? "" : ", serves keep \(serveCeiling)")
            + (reasks == 0 ? "" : ", \(reasks) reask")
            + (consumerStalls == 0 ? "" : ", \(consumerStalls) consumer stall")
            + (mutterStalls == 0 ? "" : ", \(mutterStalls) Mutter stall") + (ticks == 0 ? "" : ", \(ticks) tick")
    }

    /// This bound with no step left to take.
    var spent: Budget {
        var spent = self
        spent.copies = []
        (spent.publishes, spent.retracts, spent.asks, spent.reads, spent.serves) = (0, 0, 0, 0, 0)
        (spent.abandons, spent.closes, spent.consumerDeaths, spent.reasks) = (0, 0, 0, 0)
        (spent.consumerStalls, spent.mutterStalls, spent.ticks) = (0, 0, 0)
        return spent
    }
}

/// An owner change of Mutter's.
enum Copy: String, Hashable, Sendable {
    /// A Wayland application's text.
    case text
    /// A Wayland application's image.
    case image
    /// The screen lock's empty text.
    case emptyText
    /// Mutter owning the selection again for what it holds: a second notify of one copy.
    case reassert
    /// A Wayland application's image, which Mutter answers for with `INCR`.
    case largeImage
    /// A Wayland application's text, which Mutter answers for with `INCR`.
    case largeText
    /// An X11 application's text, owned through a window of its own client, not the window manager's.
    case application
}

/// How the client that copies answers this client's conversions by `INCR`, each as its source does.
enum Owner: String, Hashable, Sendable {
    /// Mutter 51.1 (`src/x11/meta-x11-selection-output-stream.c`): its `INCR` property is a lower bound, and a deletion
    /// of a transfer's window and property has it write that transfer's next chunk.
    case mutter
    /// xclip (`xclib.c`, `xcin`; `xclip.c`, `get_requestor`): its `INCR` property holds no item, and a deletion of any
    /// property of a transfer's window has it write that transfer's next chunk; a transfer is done once its chunk of no
    /// bytes is written.
    case xclip
    /// xsel (`xsel.c`, `change_property`, `incr_stage_1`, `incr_stage_2`, `find_incrtrack`, `complete_incr`): its
    /// `INCR` property is the byte count; a deletion of a property of any window it answered by `INCR` has it write the
    /// next chunk of its newest transfer into that property, whatever that transfer's window, each chunk after the
    /// first appended; it appends no bytes to end a transfer, which is then done, and sends a second
    /// `SelectionNotify`.
    case xsel
}

/// Something that ever held the selection.
enum Content: Hashable {
    case nothing
    case mutter(serial: Int, Copy)
    case publication(Int)
    /// What Mutter's clipboard manager read of publication `id` and owns once its window is gone.
    case copyOfPublication(Int)

    var targets: [X11Atom] {
        switch self {
        case .nothing: []
        case .mutter(_, .image), .mutter(_, .largeImage): [Atoms.png]
        case .mutter, .publication, .copyOfPublication: [Atoms.utf8, Atoms.plainUTF8]
        }
    }

    /// Whether Mutter answers a conversion of it to `target` with `INCR`.
    func answeredIncrementally(_ target: X11Atom) -> Bool {
        switch self {
        case .mutter(_, .largeImage), .mutter(_, .largeText): target != Atoms.targets
        default: false
        }
    }
}

enum Atoms {
    /// The names interned, the conversion property's a fixed one.
    static let names = X11Atoms.names(conversionProperty: "KERNOVA_SELECTION_0000000000000000")

    static func named(_ name: String) -> X11Atom {
        guard let index = names.firstIndex(of: name) else { preconditionFailure("no atom \(name)") }
        return X11Atom(UInt32(300 + index))
    }

    static let clipboard = named("CLIPBOARD")
    static let dragSelection = named("XdndSelection")
    static let targets = named("TARGETS")
    static let timestamp = named("TIMESTAMP")
    static let utf8 = named("UTF8_STRING")
    static let plainUTF8 = named("text/plain;charset=utf-8")
    static let png = named("image/png")
    static let incr = named("INCR")
    static let supportingWMCheck = named("_NET_SUPPORTING_WM_CHECK")
    /// Predefined `WINDOW`.
    static let window = X11Atom(33)
    /// Mutter's conversion property, which this client never interns.
    static let metaSelection = X11Atom(900)
}

/// A step's violation, with the steps that led to it.
struct Violation: Error, CustomStringConvertible {
    let description: String
}

// MARK: - The search

struct Simulation {
    static let root = X11Window(0x0000_03C5)
    static let mutterWindow = X11Window(0x0040_0004)
    /// The window `_NET_SUPPORTING_WM_CHECK` names, another of Mutter's client.
    static let windowManagerCheck = X11Window(0x0040_0001)
    static let applicationWindow = X11Window(0x0060_0004)
    /// The engine's deadlines, in as few ticks as tell them apart: a transfer quiet through two ends, and a close one
    /// tick old ends every transfer.
    static let deadlines = X11SelectionEngine.Deadlines(tickNanoseconds: 0, quietTicks: 2, closingTicks: 1)
    static let atoms: X11Atoms = {
        guard
            let atoms = X11Atoms(
                interned: Atoms.names.map(Atoms.named), conversionProperty: "KERNOVA_SELECTION_0000000000000000")
        else { preconditionFailure("atoms") }
        return atoms
    }()

    static func setup(maximumRequestBytes: Int) -> X11Setup {
        X11Setup(
            root: Simulation.root, resourceBase: 0x00E0_0000, resourceMask: 0x001F_FFFF,
            maximumRequestBytes: maximumRequestBytes, xfixes: 138, atoms: atoms,
            // Its sequence numbers wrap past 65,535 within a scenario.
            requestsSent: 65_520)
    }

    let budget: Budget
    private var visited: Set<World> = []
    private var trail: [Step] = []

    init(budget: Budget) {
        self.budget = budget
    }

    mutating func run() throws {
        var world = World(budget: budget, bytes: PublicationBytes(size: budget.publicationBytes))
        do {
            try world.drive(.start)
            if !budget.fromStart { try world.settle() }
            try explore(world)
        } catch let violation as Violation {
            throw Violation(
                description: "\(violation.description)\nafter: \(trail.map(\.description).joined(separator: ", "))")
        }
    }

    /// A state the search entered, the steps it can take and how many of them it took.
    private struct Frame {
        let world: World
        let steps: [Step]
        var taken = 0
    }

    /// Takes every step `world` can take, depth first, each state once, on a stack of its own rather than the
    /// thread's; a violation leaves its steps in `trail`, which holds the step into each frame but the first.
    private mutating func explore(_ world: World) throws {
        guard visited.insert(world).inserted else { return }
        var frames = [try Self.enter(world)]
        while let frame = frames.last {
            guard frame.taken < frame.steps.count else {
                frames.removeLast()
                if !frames.isEmpty { trail.removeLast() }
                continue
            }
            let step = frame.steps[frame.taken]
            frames[frames.count - 1].taken += 1
            var next = frame.world
            trail.append(step)
            try next.take(step)
            if visited.insert(next).inserted {
                frames.append(try Self.enter(next))
            } else {
                trail.removeLast()
            }
        }
    }

    /// `world` entered: checked when nothing in it is in flight.
    private static func enter(_ world: World) throws -> Frame {
        let steps = world.steps
        if !steps.contains(where: \.isInternal) { try world.checkQuiescent() }
        return Frame(world: world, steps: steps)
    }
}

/// Each publication's pulled bytes, made once per scenario: a short text, or a pattern of the publication's own.
final class PublicationBytes {
    private let size: Int?
    private var made: [Int: Data] = [:]

    init(size: Int?) {
        self.size = size
    }

    func of(_ id: Int) -> Data {
        guard let size else { return Data("publication \(id)".utf8) }
        if let bytes = made[id] { return bytes }
        let bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: ($0 &+ 7 &* id) % 251) })
        made[id] = bytes
        return bytes
    }
}

enum Step: Hashable, CustomStringConvertible {
    /// The server takes this client's next request.
    case serverTakes
    /// This client reads the next packet.
    case clientReads
    /// Mutter answers the oldest request routed to it, from what its session holds now.
    case mutterAnswers
    /// Mutter writes the next chunk of the first of its `INCR` answers whose last chunk was deleted.
    case mutterSendsChunk
    case pullCompletes(Int)
    /// The consumer of the first answer streaming whose property holds something reads it and deletes it.
    case consumerTakes
    /// The serve sink takes the oldest chunk it holds.
    case sinkTakes
    case copy(Copy)
    case publish
    case retract
    case ask
    case read
    case serve
    case abandon
    case close
    /// The consumer of the first answer streaming exits, its window destroyed.
    case consumerDies
    case reask
    case consumerStalls
    case mutterStalls
    case tick

    var isInternal: Bool {
        switch self {
        case .serverTakes, .clientReads, .mutterAnswers, .mutterSendsChunk, .pullCompletes, .consumerTakes, .sinkTakes:
            true
        case .copy, .publish, .retract, .ask, .read, .serve, .abandon, .close, .consumerDies, .reask, .consumerStalls,
            .mutterStalls, .tick:
            false
        }
    }

    var description: String {
        switch self {
        case .serverTakes: "server"
        case .clientReads: "client"
        case .mutterAnswers: "mutter"
        case .mutterSendsChunk: "mutterChunk"
        case .pullCompletes(let index): "pull\(index)"
        case .consumerTakes: "consumerTakes"
        case .sinkTakes: "sinkTakes"
        case .copy(let copy): "copy(\(copy.rawValue))"
        case .publish: "publish"
        case .retract: "retract"
        case .ask: "ask"
        case .read: "read"
        case .serve: "serve"
        case .abandon: "abandon"
        case .close: "close"
        case .consumerDies: "consumerDies"
        case .reask: "reask"
        case .consumerStalls: "consumerStalls"
        case .mutterStalls: "mutterStalls"
        case .tick: "tick"
        }
    }
}

// MARK: - The world

/// The server, Mutter, the consumers, and this client's engine with everything between them.
struct World: Hashable {
    private struct Window: Hashable {
        let ours: Bool
        /// This client hears its property changes.
        var propertyChanges: Bool
        /// This client hears its destruction.
        var structureNotify = false
        var properties: [X11Atom: Property] = [:]
    }

    private struct Property: Hashable {
        let type: X11Atom
        let format: UInt8
        var value: Data
    }

    private struct Change: Hashable {
        let owner: X11Window
        let time: UInt32
    }

    /// A consumer's request: of this client's publication `publication`, or of Mutter when nil.
    private struct Ask: Hashable {
        let publication: Int?
        let target: X11Atom
    }

    private struct Pull: Hashable {
        let id: Int
        let publication: Int
    }

    /// A consumer's `INCR` transfer: the bytes it expects, how many it has read, and whether its owner wrote its chunk
    /// of no bytes, which ends the transfer on the owner's side.
    private struct Stream: Hashable {
        let origin: Origin
        var offset = 0
        var ended = false

        enum Origin: Hashable {
            /// This client's publication.
            case publication(Int)
            /// What Mutter answered with.
            case mutter(Data)
        }

        var isOurs: Bool {
            if case .publication = origin { true } else { false }
        }
    }

    /// Mutter's `INCR` answer into `property` of a window, this client's or a consumer's: its bytes, how many it has
    /// written, and whether its chunk of no bytes is written.
    private struct MutterTransfer: Hashable {
        let source: Data
        let property: X11Atom
        let type: X11Atom
        /// The request's time.
        let time: UInt32
        /// Its place among the owner's transfers, the newest the highest.
        let serial: Int
        var sent = 0
        var ended = false
        /// The deletions that are to have the owner write its next chunk, not yet written.
        var due = 0
    }

    /// Mutter's chunk size for its `INCR` answers.
    private static let mutterChunk = 2

    var engine: X11SelectionEngine
    private var budget: Budget
    private var selectionAtom: X11Atom { budget.selection == .clipboard ? Atoms.clipboard : Atoms.dragSelection }
    private let bytes: PublicationBytes
    private let setup: X11Setup

    // The server.
    private var time: UInt32 = 1_000
    private var owner = Simulation.mutterWindow
    private var lastChange: UInt32 = 500
    private var windows: [X11Window: Window] = [:]
    private var selecting = false
    private var processed: UInt64
    /// What each owner change made the owner hold.
    private var history: [Change: Content] = [:]
    /// What the owner held when the server took this client's first `GetSelectionOwner`.
    private var atStart: Content?
    private var mutterContent = Content.mutter(serial: 0, .text)
    private var mutterSerial = 0
    /// The times of the owner changes another client made after this client's first `GetSelectionOwner` was taken.
    private var othersChanges: Set<UInt32> = []
    /// The server's latest owner change is one of those, not one of this client's.
    private var othersChangedLast = false
    /// Mutter's `INCR` answers, until the property holding the chunk of no bytes is deleted.
    private var mutterTransfers: [X11Window: MutterTransfer] = [:]
    /// Mutter answers nothing and writes no chunk.
    private var mutterStalled = false
    /// The transfers Mutter has begun.
    private var transfersBegun = 0
    /// The windows Mutter hears property changes of: each it answered by `INCR`.
    private var mutterWatches: Set<X11Window> = []
    /// The atoms interned after the handshake, by name.
    private var interned: [String: X11Atom] = [:]

    // What the engine reported.
    /// It read a notify of one of ``othersChanges`` and has not moved the generation since.
    private var unmovedChange = false

    // Between them.
    private var outbound: [X11Request] = []
    private var inbound: [X11Packet] = []
    private var mutterRequests: [X11SelectionRequest] = []
    private var asks: [X11Window: Ask] = [:]
    private var streams: [X11Window: Stream] = [:]
    /// Consumers that read nothing more.
    private var stalledConsumers: Set<X11Window> = []
    private var pulls: [Pull] = []
    private var publicationOf: [X11Window: Int] = [:]
    private var nextWindow: UInt32 = 0x0040_0100

    // The end.
    private var nextCall = 0
    private var reads: Set<Int> = []
    private var serves: [Int: (X11SelectionEngine.Holder, X11Atom)] = [:]
    /// Of each serve waiting, the bytes its chunks brought.
    private var received: [Int: Int] = [:]
    /// The serves whose latest chunk the sink holds, oldest first.
    private var sinking: [Int] = []
    private var holding: X11SelectionEngine.Holder?
    private var holdingTarget: X11Atom?
    /// ``Input/close`` was handed in; then whether ``Output/closed`` came.
    private var closing: Bool?
    /// Ticks since ``Input/close``.
    private var closingAge = 0

    init(budget: Budget, bytes: PublicationBytes) {
        self.budget = budget
        self.bytes = bytes
        setup = Simulation.setup(maximumRequestBytes: budget.maximumRequestBytes)
        engine = X11SelectionEngine(setup: setup, selection: budget.selection, deadlines: Simulation.deadlines)
        processed = setup.requestsSent
        history[Change(owner: owner, time: lastChange)] = mutterContent
    }

    static func == (lhs: World, rhs: World) -> Bool {
        lhs.key == rhs.key
    }

    /// The key, its payloads hashed by size and first bytes: `Data` hashes every byte, and a publication of mebibytes
    /// hashed whole at every state costs more than the search itself. The engine, which hashes the payloads it holds
    /// in full, is left to equality when the publications are that large.
    func hash(into hasher: inout Hasher) {
        hasher.combine(budget)
        hasher.combine(time)
        hasher.combine(processed)
        hasher.combine(owner)
        hasher.combine(lastChange)
        hasher.combine(selecting)
        hasher.combine(history)
        hasher.combine(atStart)
        hasher.combine(mutterContent)
        hasher.combine(mutterRequests)
        hasher.combine(asks)
        hasher.combine(streams)
        hasher.combine(pulls)
        hasher.combine(publicationOf)
        hasher.combine(reads)
        hasher.combine(received)
        hasher.combine(sinking)
        hasher.combine(holding)
        hasher.combine(holdingTarget)
        hasher.combine(othersChanges)
        hasher.combine(othersChangedLast)
        hasher.combine(unmovedChange)
        hasher.combine(closing)
        hasher.combine(closingAge)
        hasher.combine(mutterStalled)
        hasher.combine(transfersBegun)
        hasher.combine(mutterWatches)
        hasher.combine(interned)
        hasher.combine(stalledConsumers)
        hasher.combine(serves.keys.sorted())
        if budget.publicationBytes == nil {
            hasher.combine(engine)
        } else {
            hasher.combine(engine.generation)
            hasher.combine(engine.ownGeneration)
            hasher.combine(engine.standingPublication)
        }
        for request in outbound {
            if case .changeProperty(let window, let property, let type, let format, let append, let data) = request {
                hasher.combine(window)
                hasher.combine(property)
                hasher.combine(type)
                hasher.combine(format)
                hasher.combine(append)
                Self.combine(data, into: &hasher)
            } else {
                hasher.combine(request)
            }
        }
        for packet in inbound {
            if case .reply(let sequence, let data) = packet {
                hasher.combine(sequence)
                Self.combine(data, into: &hasher)
            } else {
                hasher.combine(packet)
            }
        }
        for (window, state) in windows.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            hasher.combine(window)
            hasher.combine(state.propertyChanges)
            hasher.combine(state.structureNotify)
            for (property, value) in state.properties.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                hasher.combine(property)
                hasher.combine(value.type)
                Self.combine(value.value, into: &hasher)
            }
        }
        for (window, transfer) in mutterTransfers.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            hasher.combine(window)
            hasher.combine(transfer.property)
            hasher.combine(transfer.serial)
            hasher.combine(transfer.sent)
            hasher.combine(transfer.ended)
            hasher.combine(transfer.due)
        }
    }

    /// `data` by its size and its first bytes.
    private static func combine(_ data: Data, into hasher: inout Hasher) {
        hasher.combine(data.count)
        hasher.combine(data.prefix(32))
    }

    /// Everything that decides what can happen next.
    private var key: Key {
        Key(
            engine: engine, budget: budget, time: time, owner: owner, lastChange: lastChange, windows: windows,
            selecting: selecting, processed: processed, history: history, atStart: atStart,
            mutterContent: mutterContent, outbound: outbound, inbound: inbound, mutterRequests: mutterRequests,
            asks: asks, streams: streams, pulls: pulls, publicationOf: publicationOf, reads: reads,
            serves: serves.mapValues { Served(holder: $0.0, target: $0.1) }, received: received, sinking: sinking,
            holding: holding, holdingTarget: holdingTarget, othersChanges: othersChanges,
            othersChangedLast: othersChangedLast, unmovedChange: unmovedChange, mutterTransfers: mutterTransfers,
            mutterStalled: mutterStalled, transfersBegun: transfersBegun, mutterWatches: mutterWatches,
            interned: interned, stalledConsumers: stalledConsumers, closing: closing, closingAge: closingAge)
    }

    private struct Served: Hashable {
        let holder: X11SelectionEngine.Holder
        let target: X11Atom
    }

    private struct Key: Hashable {
        let engine: X11SelectionEngine
        let budget: Budget
        let time: UInt32
        let owner: X11Window
        let lastChange: UInt32
        let windows: [X11Window: Window]
        let selecting: Bool
        let processed: UInt64
        let history: [Change: Content]
        let atStart: Content?
        let mutterContent: Content
        let outbound: [X11Request]
        let inbound: [X11Packet]
        let mutterRequests: [X11SelectionRequest]
        let asks: [X11Window: Ask]
        let streams: [X11Window: Stream]
        let pulls: [Pull]
        let publicationOf: [X11Window: Int]
        let reads: Set<Int>
        let serves: [Int: Served]
        let received: [Int: Int]
        let sinking: [Int]
        let holding: X11SelectionEngine.Holder?
        let holdingTarget: X11Atom?
        let othersChanges: Set<UInt32>
        let othersChangedLast: Bool
        let unmovedChange: Bool
        let mutterTransfers: [X11Window: MutterTransfer]
        let mutterStalled: Bool
        let transfersBegun: Int
        let mutterWatches: Set<X11Window>
        let interned: [String: X11Atom]
        let stalledConsumers: Set<X11Window>
        let closing: Bool?
        let closingAge: Int
    }

    /// The bytes `content` serves as `target`; nil when it does not offer it.
    private func bytes(of content: Content, _ target: X11Atom) -> Data? {
        guard content.targets.contains(target) else { return nil }
        switch content {
        case .nothing: return nil
        case .mutter(let serial, .text), .mutter(let serial, .reassert), .mutter(let serial, .application):
            return Data("text \(serial)".utf8)
        case .mutter(_, .emptyText): return Data()
        case .mutter(let serial, .image), .mutter(let serial, .largeImage): return Data("png \(serial)".utf8)
        case .mutter(let serial, .largeText): return Data("t \(serial)".utf8)
        case .publication(let id), .copyOfPublication(let id): return bytes.of(id)
        }
    }

    /// The first consumer that reads, whose answer streams and whose window holds a property for it to read.
    private var readyConsumer: X11Window? {
        streams.keys.sorted { $0.rawValue < $1.rawValue }.first { window in
            !stalledConsumers.contains(window) && windows[window]?.properties[Atoms.metaSelection] != nil
        }
    }

    /// The first consumer that reads whose answer from this client streams with nothing of it in flight: its last
    /// change heard and every request to it taken, as a consumer finds it once it gives up waiting for the next chunk.
    private var quietConsumer: X11Window? {
        streams.keys.sorted { $0.rawValue < $1.rawValue }.first { window in
            guard let stream = streams[window], stream.isOurs, !stream.ended, !stalledConsumers.contains(window) else {
                return false
            }
            return !outbound.contains { Self.addressee(of: $0) == window }
                && !inbound.contains { packet in
                    if case .event(_, .propertyNotify(window, _, _, _)) = packet { true } else { false }
                }
        }
    }

    /// The first consumer that reads whose answer from this client streams, not yet ended.
    private var streamingConsumer: X11Window? {
        streams.keys.sorted { $0.rawValue < $1.rawValue }.first { window in
            streams[window].map { $0.isOurs && !$0.ended } == true && !stalledConsumers.contains(window)
        }
    }

    /// The window a request to a consumer's window addresses.
    private static func addressee(of request: X11Request) -> X11Window? {
        switch request {
        case .changeProperty(let window, _, _, _, _, _), .selectInput(let window, _): window
        case .sendSelectionNotify(let requestor, _, _, _, _): requestor
        default: nil
        }
    }

    /// The first of Mutter's `INCR` answers whose next chunk is due.
    private var dueTransfer: X11Window? {
        mutterTransfers.keys.sorted { $0.rawValue < $1.rawValue }.first { (mutterTransfers[$0]?.due ?? 0) > 0 }
    }

    /// Mutter's `INCR` answers into this client's windows.
    private var mutterTransfersToUs: [X11Window] {
        mutterTransfers.keys.filter { windows[$0]?.ours ?? true }.sorted { $0.rawValue < $1.rawValue }
    }

    /// This client's answers streaming to consumers that read them, not yet ended.
    private var liveStreams: [X11Window] {
        streams.filter { $0.value.isOurs && !$0.value.ended && !stalledConsumers.contains($0.key) }.map(\.key)
    }

    var steps: [Step] {
        guard closing != true else { return [] }
        var steps: [Step] = []
        if !outbound.isEmpty { steps.append(.serverTakes) }
        if !inbound.isEmpty { steps.append(.clientReads) }
        if !mutterStalled, !mutterRequests.isEmpty { steps.append(.mutterAnswers) }
        if !mutterStalled, dueTransfer != nil { steps.append(.mutterSendsChunk) }
        steps += pulls.indices.map(Step.pullCompletes)
        if readyConsumer != nil { steps.append(.consumerTakes) }
        if !sinking.isEmpty { steps.append(.sinkTakes) }
        if budget.ticks > 0, steps.isEmpty || closing == false { steps.append(.tick) }
        if !mutterStalled, let copy = budget.copies.first { steps.append(.copy(copy)) }
        if budget.publishes > 0, closing == nil { steps.append(.publish) }
        if budget.retracts > 0, closing == nil, engine.standingPublication != nil { steps.append(.retract) }
        if budget.asks > 0, publicationOf[owner] != nil { steps.append(.ask) }
        if budget.reads > 0, closing == nil { steps.append(.read) }
        if budget.serves > 0, closing == nil, holdingTarget != nil { steps.append(.serve) }
        if budget.abandons > 0, !serves.isEmpty { steps.append(.abandon) }
        if budget.closes > 0, closing == nil { steps.append(.close) }
        if budget.consumerDeaths > 0, streams.values.contains(where: \.isOurs) { steps.append(.consumerDies) }
        if budget.reasks > 0, quietConsumer != nil { steps.append(.reask) }
        if budget.consumerStalls > 0, streamingConsumer != nil { steps.append(.consumerStalls) }
        if budget.mutterStalls > 0, !mutterStalled { steps.append(.mutterStalls) }
        return steps
    }

    mutating func take(_ step: Step) throws {
        switch step {
        case .serverTakes:
            try serverTakes(outbound.removeFirst())
        case .clientReads:
            try drive(.packet(inbound.removeFirst()))
        case .mutterAnswers:
            try mutterAnswers(mutterRequests.removeFirst())
        case .mutterSendsChunk:
            if let window = dueTransfer { mutterSendsChunk(into: window) }
        case .pullCompletes(let index):
            let pull = pulls.remove(at: index)
            try drive(.pulled(id: pull.id, bytes.of(pull.publication)))
        case .consumerTakes:
            if let window = readyConsumer { try consumerTakes(window) }
        case .sinkTakes:
            try drive(.taken(id: sinking.removeFirst()))
        case .copy(let copy):
            budget.copies.removeFirst()
            mutterCopies(copy)
        case .publish:
            budget.publishes -= 1
            nextCall += 1
            let id = nextCall
            let outputs = try drive(
                .publish(
                    id: id, concealed: false,
                    offered: [Atoms.utf8, Atoms.plainUTF8].map { .init(target: $0, item: 0, representation: 0) }))
            for case .request(.createWindow(let window, _, let mask)) in outputs where mask != 0 {
                publicationOf[window] = id
            }
        case .retract:
            budget.retracts -= 1
            guard let id = engine.standingPublication else { return }
            try drive(.retract(id: id))
        case .ask:
            budget.asks -= 1
            consumerAsks()
        case .read:
            budget.reads -= 1
            nextCall += 1
            reads.insert(nextCall)
            try drive(.read(id: nextCall))
        case .serve:
            budget.serves -= 1
            guard let holding, let holdingTarget else { return }
            nextCall += 1
            serves[nextCall] = (holding, holdingTarget)
            received[nextCall] = 0
            try drive(.serve(id: nextCall, holding, target: holdingTarget, ceiling: budget.serveCeiling))
        case .abandon:
            budget.abandons -= 1
            guard let id = serves.keys.max() else { return }
            forget(serve: id)
            try drive(.abandon(id: id))
        case .close:
            budget.closes -= 1
            closing = false
            // The adapter ends every serve waiting at once.
            for id in serves.keys { forget(serve: id) }
            try drive(.close)
        case .consumerDies:
            budget.consumerDeaths -= 1
            guard let window = streams.filter(\.value.isOurs).keys.min(by: { $0.rawValue < $1.rawValue }) else {
                return
            }
            consumerDies(window)
        case .reask:
            budget.reasks -= 1
            if let window = quietConsumer { consumerReasks(window) }
        case .consumerStalls:
            budget.consumerStalls -= 1
            if let window = streamingConsumer { stalledConsumers.insert(window) }
        case .mutterStalls:
            budget.mutterStalls -= 1
            mutterStalled = true
        case .tick:
            budget.ticks -= 1
            try tick()
            try checkCloseEnds()
        }
    }

    /// Whether a close is as old as its deadline.
    private var pastDeadline: Bool { closing != nil && closingAge >= Simulation.deadlines.closingTicks }

    /// (j) once a close is as old as its deadline, nothing Mutter or a consumer does from then on holds it: with Mutter
    /// silent, though the packets it sent are still read, the close ends.
    private func checkCloseEnds() throws {
        guard closing == false, pastDeadline else { return }
        var probe = self
        probe.budget = budget.spent
        while let step = probe.steps.first(where: { $0.isInternal && $0 != .mutterSendsChunk && $0 != .mutterAnswers })
        {
            try probe.take(step)
        }
        guard probe.closing == true else {
            throw Violation(description: "(j) a close outlived its deadline with Mutter's INCR answers draining")
        }
    }

    /// One tick of the engine's clock.
    mutating func tick() throws {
        if closing == false { closingAge += 1 }
        try drive(.tick)
    }

    /// Serve `id` no longer waits: nothing more may be output for it.
    private mutating func forget(serve id: Int) {
        serves[id] = nil
        received[id] = nil
        sinking.removeAll { $0 == id }
    }

    // MARK: This client's side

    /// Hands the engine `input` and takes what it gives back, checking (d) and each fact it reports.
    @discardableResult
    mutating func drive(_ input: X11SelectionEngine.Input) throws -> [X11SelectionEngine.Output] {
        let generation = engine.generation
        let own = engine.ownGeneration
        if case .packet(.event(_, .ownerChanged(_, _, let time))) = input, othersChanges.contains(time) {
            unmovedChange = true
        }
        let outputs = engine.handle(input)
        let moves = outputs.filter { $0 == .replaced }.count
        let ownWrite = moves == 0 && engine.generation == generation + 1 && engine.ownGeneration == engine.generation
        switch input {
        case .publish, .retract:
            guard ownWrite else {
                throw Violation(
                    description: "(d) an own write moved the generation \(generation) to \(engine.generation)")
            }
        case .close where engine.generation != generation:
            guard ownWrite else {
                throw Violation(description: "(d) a close moved the generation \(generation) to \(engine.generation)")
            }
        default:
            guard engine.generation == generation + moves, engine.ownGeneration == own else {
                throw Violation(
                    description: "(d) the generation moved \(generation) to \(engine.generation) with \(moves) "
                        + "replacements, the own generation \(String(describing: own)) to "
                        + "\(String(describing: engine.ownGeneration))")
            }
        }
        try absorb(outputs)
        return outputs
    }

    /// Takes the engine's outputs, checking each fact it reports.
    private mutating func absorb(_ outputs: [X11SelectionEngine.Output]) throws {
        for output in outputs {
            switch output {
            case .request(let request):
                outbound.append(request)
            case .pull(let id, let publication, _, _):
                pulls.append(Pull(id: id, publication: publication))
            case .readEnded(let id, let reading):
                guard reads.remove(id) != nil else { throw Violation(description: "read \(id) ended twice") }
                if case .holds(let holder, let flavors) = reading, !flavors.isEmpty {
                    guard let holder else { throw Violation(description: "flavors without a holder") }
                    try checkAnothers(holder)
                    self.holding = holder
                    holdingTarget = flavors[0].target
                }
            case .serveChunk(let id, let chunk):
                try sink(chunk, of: id)
            case .serveEnded(let id, let served):
                try ended(serve: id, served)
            case .failed(let reason):
                throw Violation(description: "the engine failed: \(reason)")
            case .replaced:
                guard unmovedChange else {
                    throw Violation(description: "(d) the generation moved with no other client's change read since")
                }
                unmovedChange = false
            case .closed:
                guard closing == false else { throw Violation(description: "closed with no close") }
                guard
                    closingAge >= Simulation.deadlines.closingTicks
                        || (mutterStalled || mutterTransfersToUs.isEmpty) && liveStreams.isEmpty
                else {
                    throw Violation(
                        description: "(h) closed with Mutter's INCR answers into \(mutterTransfersToUs) and "
                            + "consumers' into \(liveStreams) in flight")
                }
                closing = true
            case .released:
                break
            }
        }
    }

    /// (a), (f): the next chunk of serve `id` is the next of its holding's bytes, kept within its ceiling, and comes
    /// only once the one before was taken.
    private mutating func sink(_ chunk: Data, of id: Int) throws {
        guard let (holder, target) = serves[id], let offset = received[id] else {
            throw Violation(description: "a chunk for serve \(id), which waits for none")
        }
        guard !sinking.contains(id) else {
            throw Violation(description: "(f) serve \(id) was sent a chunk before it took the one before")
        }
        guard let expected = content(of: holder).flatMap({ bytes(of: $0, target) }),
            offset + chunk.count <= expected.count,
            chunk == expected[expected.startIndex + offset..<expected.startIndex + offset + chunk.count]
        else {
            throw Violation(description: "(a) serve \(id) got a chunk not of the holding it was read from")
        }
        guard offset + chunk.count <= budget.serveCeiling else {
            throw Violation(description: "(a) serve \(id) was sent more than its ceiling")
        }
        received[id] = offset + chunk.count
        sinking.append(id)
    }

    /// (a): serve `id` ended with what its holding serves, or failed.
    private mutating func ended(serve id: Int, _ served: X11SelectionEngine.Served) throws {
        guard let (holder, target) = serves[id], let offset = received[id] else {
            throw Violation(description: "serve \(id) ended, which waits for nothing")
        }
        guard !sinking.contains(id) else {
            throw Violation(description: "serve \(id) ended with a chunk still to take")
        }
        forget(serve: id)
        let expected = content(of: holder).flatMap { bytes(of: $0, target) }
        switch served {
        case .bytes(let bytes) where bytes != expected || bytes.count > budget.serveCeiling:
            throw Violation(
                description: "(a) served \(String(decoding: bytes, as: UTF8.self)) for the holding of "
                    + "\(String(describing: content(of: holder)))")
        case .incremental where expected?.count != offset:
            throw Violation(
                description: "(a) serve \(id) ended after \(offset) bytes of \(String(describing: expected))")
        case .tooLarge where (expected?.count ?? 0) <= budget.serveCeiling:
            throw Violation(description: "(a) serve \(id) failed as too large, of \(String(describing: expected))")
        case .bytes, .incremental, .tooLarge, .movedOn, .notListed, .refused, .readFailed:
            break
        }
    }

    /// What the owner change `holder` was resolved from made the owner hold.
    private func content(of holder: X11SelectionEngine.Holder) -> Content? {
        holder.time == 0 ? atStart : history[Change(owner: holder.owner, time: holder.time)]
    }

    /// (c): `holder` is another client's own holding.
    private func checkAnothers(_ holder: X11SelectionEngine.Holder) throws {
        switch content(of: holder) {
        case .mutter(_, .application) where budget.selection == .drag:
            throw Violation(description: "(c) a read of the drag selection reported an application's holding")
        case .mutter: return
        case let content:
            throw Violation(description: "(c) a read reported \(String(describing: content)) as another's holding")
        }
    }

    /// Takes every internal step, the first enabled each time, until none is.
    mutating func settle() throws {
        while let step = steps.first(where: \.isInternal) { try take(step) }
    }

    /// (b), or, where a consumer or Mutter stalled, (j) and then (b) once Mutter answers late.
    func checkQuiescent() throws {
        guard mutterStalled || streams.keys.contains(where: stalledConsumers.contains) else {
            guard !engine.waitsOnClock else {
                throw Violation(description: "(j) the engine waits on the clock with nothing in flight")
            }
            return try checkSettled()
        }
        var probe = self
        probe.budget = budget.spent
        for _ in 0..<Simulation.deadlines.quietTicks + Simulation.deadlines.closingTicks {
            try probe.tick()
            try probe.settle()
            guard probe.closing != false || probe.closingAge < Simulation.deadlines.closingTicks else {
                throw Violation(description: "(j) a close outlived its deadline")
            }
        }
        guard !probe.engine.waitsOnClock, probe.reads.isEmpty, probe.serves.isEmpty, probe.closing != false else {
            throw Violation(
                description: "(j) past every deadline, the engine waits on the clock \(probe.engine.waitsOnClock), "
                    + "reads \(probe.reads) and serves \(probe.serves.keys) wait, closed \(String(describing: probe.closing))"
            )
        }
        guard probe.closing == nil else { return }
        probe.mutterStalled = false
        try probe.settle()
        try probe.checkSettled()
    }

    /// (b): a read now, run to its end with nothing else happening, reports what the server's owner holds; no read or
    /// serve the end made is left waiting; no `INCR` transfer is left standing but to a consumer that stalled; and a
    /// close has ended.
    private func checkSettled() throws {
        // A close past its deadline ended the transfers Mutter and the consumers had left.
        guard mutterTransfers.isEmpty || closing == true && pastDeadline else {
            throw Violation(description: "(b) Mutter's INCR answers into \(mutterTransfers.keys) wait for this client")
        }
        let waiting = streams.filter { !stalledConsumers.contains($0.key) }
        guard waiting.isEmpty || closing == true && (pastDeadline || waiting.values.allSatisfy(\.ended)) else {
            throw Violation(description: "(b) consumers' INCR transfers into \(waiting.keys) wait for this client")
        }
        guard closing == nil else {
            guard closing == true else { throw Violation(description: "(b) a close waits with nothing in flight") }
            return
        }
        guard reads.isEmpty, serves.isEmpty else {
            throw Violation(description: "(b) nothing is in flight, and reads \(reads) and serves \(serves.keys) wait")
        }
        guard !(othersChangedLast && unmovedChange) else {
            throw Violation(description: "(b) another client's change is the latest, and the generation did not move")
        }
        var probe = self
        probe.budget = budget.spent
        probe.nextCall += 1
        let id = probe.nextCall
        probe.reads.insert(id)
        var reading: X11SelectionEngine.Reading?
        var outputs = try probe.drive(.read(id: id))
        while true {
            for case .readEnded(id, let ended) in outputs { reading = ended }
            if let reading { return try check(reading) }
            guard let step = probe.steps.first(where: \.isInternal) else {
                throw Violation(description: "(b) a read waits with nothing in flight")
            }
            outputs = []
            switch step {
            case .clientReads: outputs = try probe.drive(.packet(probe.inbound.removeFirst()))
            default: try probe.take(step)
            }
        }
    }

    private func check(_ reading: X11SelectionEngine.Reading) throws {
        let held = currentContent
        if budget.selection == .drag, owner == Simulation.applicationWindow {
            guard reading == .holds(nil, []) else {
                throw Violation(description: "(c) an application holds the drag selection, and a read found \(reading)")
            }
            return
        }
        switch (held, reading) {
        case (.publication, .ownPublication):
            return
        case (_, .holds(let holder, let flavors)) where bytes(of: held, held.targets.first ?? .none)?.isEmpty ?? true:
            if flavors.isEmpty { return }
            throw Violation(description: "(b) the server holds \(held); a read found \(String(describing: holder))")
        case (_, .holds(let holder?, let flavors)) where !flavors.isEmpty && content(of: holder) == held:
            return
        default:
            throw Violation(description: "(b) the server's owner holds \(held), and a read found \(reading)")
        }
    }

    // MARK: The server

    private var sequence: UInt16 { UInt16(truncatingIfNeeded: processed) }

    /// Mutter or the application owns, answering from what it last copied.
    private var otherClientOwns: Bool {
        owner == Simulation.mutterWindow || owner == Simulation.applicationWindow
    }

    private var currentContent: Content {
        if owner == .none { return .nothing }
        if otherClientOwns { return mutterContent }
        return publicationOf[owner].map(Content.publication) ?? .nothing
    }

    private mutating func serverTakes(_ request: X11Request) throws {
        processed += 1
        time += 1
        switch request {
        case .createWindow(let window, _, let mask):
            windows[window] = Window(ours: true, propertyChanges: mask & 0x0040_0000 != 0)
        case .selectInput(let window, let mask):
            guard var target = windows[window] else { return badWindow(window) }
            target.propertyChanges = mask & 0x0040_0000 != 0
            target.structureNotify = mask & 0x0002_0000 != 0
            windows[window] = target
        case .destroyWindow(let window):
            guard windows.removeValue(forKey: window) != nil else { return badWindow(window) }
            guard mutterTransfers[window] == nil else {
                throw Violation(description: "(e) window \(window) was destroyed under Mutter's INCR answer")
            }
            if owner == window, let id = publicationOf[window] {
                // A destroyed owner: the selection is unowned, and Mutter owns what its clipboard manager read.
                setOwner(.none, at: time, holding: .nothing, byOthers: true)
                time += 1
                mutterContent = .copyOfPublication(id)
                setOwner(Simulation.mutterWindow, at: time, holding: mutterContent, byOthers: true)
            }
        case .changeProperty(let window, let property, let type, let format, let append, let data):
            guard var target = windows[window] else { return badWindow(window) }
            if !target.ours, streams[window].map(\.isOurs) ?? (asks[window]?.publication != nil) != true {
                throw Violation(
                    description: "(i) this client wrote into \(window), whose consumer's latest request it does not "
                        + "answer")
            }
            if streams[window]?.isOurs == true {
                guard target.properties[property] == nil else {
                    throw Violation(
                        description: "(f) a chunk was written to \(window) before its consumer deleted the last")
                }
                if data.isEmpty { streams[window]?.ended = true }
            }
            if append, var existing = target.properties[property] {
                existing.value += data
                target.properties[property] = existing
            } else {
                target.properties[property] = Property(type: type, format: format, value: data)
            }
            windows[window] = target
            if target.propertyChanges { notifyProperty(window, property, deleted: false) }
        case .deleteProperty(let window, let property):
            guard var target = windows[window] else { return badWindow(window) }
            guard target.properties.removeValue(forKey: property) != nil else { return }
            windows[window] = target
            propertyDeleted(window, property)
        case .getProperty(Simulation.root, Atoms.supportingWMCheck, false, _):
            let named = Simulation.windowManagerCheck.rawValue
            inbound.append(
                propertyReply(
                    sequence, type: Atoms.window, format: 32, after: 0,
                    Data((0..<4).map { UInt8(truncatingIfNeeded: named >> (8 * $0)) })))
        case .getProperty(let window, let property, let delete, let longLength):
            guard var target = windows[window] else { return badWindow(window) }
            let value = target.properties[property]
            let bytes = value?.value ?? Data()
            let read = bytes.prefix(Int(longLength) * 4)
            let after = UInt32(bytes.count - read.count)
            let deletes = delete && after == 0 && value != nil
            if deletes { target.properties[property] = nil }
            windows[window] = target
            inbound.append(
                propertyReply(
                    sequence, type: value?.type ?? .none, format: value?.format ?? 0, after: after, Data(read)))
            if deletes { propertyDeleted(window, property) }
        case .setSelectionOwner(let window, let selection, let requested):
            guard selection == selectionAtom else { return }
            let changed = requested == 0 ? time : requested
            guard changed >= lastChange, changed <= time else { return }
            setOwner(
                window, at: changed, holding: publicationOf[window].map(Content.publication) ?? .nothing,
                byOthers: false)
        case .getSelectionOwner:
            if atStart == nil { atStart = currentContent }
            inbound.append(ownerReply(sequence, owner))
        case .convertSelection(let requestor, let selection, let target, let property, let requested):
            let request = X11SelectionRequest(
                time: requested, owner: owner, requestor: requestor, selection: selection, target: target,
                property: property)
            if owner == .none {
                inbound.append(
                    .event(
                        sequence: sequence,
                        .selectionNotify(
                            time: requested, requestor: requestor, selection: selection, target: target,
                            property: .none)))
            } else if otherClientOwns {
                mutterRequests.append(request)
            } else {
                inbound.append(.event(sequence: sequence, .selectionRequest(request)))
            }
        case .sendSelectionNotify(let requestor, let requested, let selection, let target, let property):
            guard let window = windows[requestor] else { return badWindow(requestor) }
            guard !window.ours else {
                // This client answering its own conversion.
                return inbound.append(
                    .event(
                        sequence: sequence,
                        .selectionNotify(
                            time: requested, requestor: requestor, selection: selection, target: target,
                            property: property)))
            }
            guard let ask = asks.removeValue(forKey: requestor), let publication = ask.publication else {
                throw Violation(description: "a SelectionNotify to \(requestor), which asked this client nothing")
            }
            guard property != .none else { return }
            let expected = bytes(of: .publication(publication), target)
            guard target == ask.target, let answer = window.properties[property] else {
                throw Violation(description: "(a) a consumer asking publication \(publication) got nothing")
            }
            if answer.type == Atoms.incr {
                guard answer.format == 32, answer.value.count == 4,
                    setup.maximumRequestBytes - 28 < expected?.count ?? 0
                else {
                    throw Violation(
                        description: "(a) a consumer was answered INCR \(answer) for \(String(describing: expected))")
                }
                streams[requestor] = Stream(origin: .publication(publication))
            } else if answer.value != expected {
                throw Violation(
                    description: "(a) a consumer asking publication \(publication) got \(answer.value.count) bytes")
            }
        case .xfixesSelectSelectionInput:
            selecting = true
        case .internAtom(let name):
            let atom = interned[name] ?? X11Atom(UInt32(1_000 + interned.count))
            interned[name] = atom
            var reply = Data(count: 32)
            reply[0] = 1
            put(sequence, at: 2, in: &reply)
            put(atom.rawValue, at: 8, in: &reply)
            inbound.append(.reply(sequence: sequence, reply))
        case .queryExtension, .xfixesQueryVersion, .bigRequestsEnable:
            throw Violation(description: "a handshake request after the handshake: \(request)")
        }
    }

    private mutating func badWindow(_ window: X11Window) {
        inbound.append(
            .error(X11Error(code: 3, sequence: sequence, value: window.rawValue, minorOpcode: 0, majorOpcode: 0)))
    }

    /// This client hears `property` of `window` change, when it selected that.
    private mutating func notifyProperty(_ window: X11Window, _ property: X11Atom, deleted: Bool) {
        inbound.append(
            .event(sequence: sequence, .propertyNotify(window: window, atom: property, time: time, deleted: deleted)))
    }

    /// `property` of `window` was deleted: this client hears it when it selected that, and Mutter writes the next chunk
    /// of the `INCR` answer the deletion is for, as ``Budget/owner`` tells it, or is done once the chunk of no bytes
    /// went.
    private mutating func propertyDeleted(_ window: X11Window, _ property: X11Atom) {
        if windows[window]?.propertyChanges == true { notifyProperty(window, property, deleted: true) }
        guard let answered = transfer(deleting: property, of: window), var transfer = mutterTransfers[answered] else {
            return
        }
        if transfer.ended {
            mutterTransfers[answered] = nil
        } else {
            transfer.due += 1
            mutterTransfers[answered] = transfer
        }
    }

    /// The window of the `INCR` answer a deletion of `property` of `window` has Mutter write the next chunk of.
    private func transfer(deleting property: X11Atom, of window: X11Window) -> X11Window? {
        switch budget.owner {
        case .mutter:
            return mutterTransfers[window]?.property == property ? window : nil
        case .xclip:
            return mutterTransfers[window] == nil ? nil : window
        case .xsel:
            guard mutterWatches.contains(window) else { return nil }
            let named = mutterTransfers.filter { $0.value.property == property }
            return named.max { $0.value.serial < $1.value.serial }?.key
        }
    }

    private mutating func setOwner(_ window: X11Window, at changed: UInt32, holding: Content, byOthers: Bool) {
        owner = window
        lastChange = changed
        history[Change(owner: window, time: changed)] = holding
        if byOthers, atStart != nil, selecting { othersChanges.insert(changed) }
        othersChangedLast = byOthers && atStart != nil && selecting
        if selecting {
            inbound.append(
                .event(sequence: sequence, .ownerChanged(owner: window, selection: selectionAtom, timestamp: changed))
            )
        }
    }

    // MARK: Mutter and the consumers

    private mutating func mutterCopies(_ copy: Copy) {
        time += 1
        if copy != .reassert {
            mutterSerial += 1
            mutterContent = .mutter(serial: mutterSerial, copy)
        }
        let window = copy == .application ? Simulation.applicationWindow : Simulation.mutterWindow
        setOwner(window, at: time, holding: mutterContent, byOthers: true)
    }

    /// Mutter answers `request` from what the selection holds when it does, into the window it was asked from: by
    /// `INCR` for its large copies, its lower bound the size of its first chunk.
    private mutating func mutterAnswers(_ request: X11SelectionRequest) throws {
        time += 1
        let content = currentContent
        var answered = X11Atom.none
        guard var window = windows[request.requestor] else {
            throw Violation(description: "(e) Mutter answered into window \(request.requestor), which is gone")
        }
        guard window.ours else { return mutterAnswersConsumer(request) }
        if content.answeredIncrementally(request.target), let source = bytes(of: content, request.target) {
            let items: [UInt32] =
                switch budget.owner {
                case .mutter: [UInt32(min(Self.mutterChunk, source.count))]
                case .xclip: []
                case .xsel: [UInt32(source.count)]
                }
            window.properties[request.property] = Property(
                type: Atoms.incr, format: 32,
                value: Data(items.flatMap { item in (0..<4).map { UInt8(truncatingIfNeeded: item >> (8 * $0)) } }))
            transfersBegun += 1
            mutterTransfers[request.requestor] = MutterTransfer(
                source: source, property: request.property, type: request.target, time: request.time,
                serial: transfersBegun)
            mutterWatches.insert(request.requestor)
            answered = request.property
        } else if request.target == Atoms.targets, !content.targets.isEmpty {
            let atoms = content.targets + [Atoms.targets, Atoms.timestamp]
            window.properties[request.property] = Property(
                type: .atom, format: 32,
                value: Data(
                    atoms.flatMap { atom in (0..<4).map { UInt8(truncatingIfNeeded: atom.rawValue >> (8 * $0)) } }))
            answered = request.property
        } else if let bytes = bytes(of: content, request.target) {
            window.properties[request.property] = Property(type: request.target, format: 8, value: bytes)
            answered = request.property
        }
        windows[request.requestor] = window
        if answered != .none, window.propertyChanges { notifyProperty(request.requestor, answered, deleted: false) }
        inbound.append(
            .event(
                sequence: sequence,
                .selectionNotify(
                    time: request.time, requestor: request.requestor, selection: request.selection,
                    target: request.target, property: answered)))
    }

    /// Mutter answers a consumer's request from what it holds, if it still owns the selection: the consumer reads the
    /// answer and deletes it, which, for an `INCR` answer, starts the transfer.
    private mutating func mutterAnswersConsumer(_ request: X11SelectionRequest) {
        let (requestor, property) = (request.requestor, request.property)
        asks[requestor] = nil
        guard owner == Simulation.mutterWindow, let source = bytes(of: mutterContent, request.target) else { return }
        let incremental = mutterContent.answeredIncrementally(request.target)
        windows[requestor]?.properties[property] =
            incremental
            ? Property(
                type: Atoms.incr, format: 32, value: Data([UInt8(min(Self.mutterChunk, source.count)), 0, 0, 0]))
            : Property(type: request.target, format: 8, value: source)
        if windows[requestor]?.propertyChanges == true { notifyProperty(requestor, property, deleted: false) }
        if incremental {
            transfersBegun += 1
            mutterTransfers[requestor] = MutterTransfer(
                source: source, property: property, type: request.target, time: request.time, serial: transfersBegun)
            mutterWatches.insert(requestor)
            streams[requestor] = Stream(origin: .mutter(source))
        }
        windows[requestor]?.properties[property] = nil
        propertyDeleted(requestor, property)
    }

    /// Mutter writes its next chunk into `window`, or, once every byte went, its chunk of no bytes.
    private mutating func mutterSendsChunk(into window: X11Window) {
        guard var transfer = mutterTransfers[window], var target = windows[window] else { return }
        let chunk = transfer.source.dropFirst(transfer.sent).prefix(Self.mutterChunk)
        let appends = budget.owner == .xsel && transfer.sent > 0
        transfer.sent += chunk.count
        transfer.ended = chunk.isEmpty
        transfer.due -= 1
        mutterTransfers[window] = transfer
        if appends, var existing = target.properties[transfer.property] {
            existing.value += chunk
            target.properties[transfer.property] = existing
        } else {
            target.properties[transfer.property] = Property(type: transfer.type, format: 8, value: Data(chunk))
        }
        windows[window] = target
        if target.propertyChanges { notifyProperty(window, transfer.property, deleted: false) }
        guard transfer.ended, budget.owner != .mutter else { return }
        mutterTransfers[window] = nil
        guard budget.owner == .xsel, target.ours else { return }
        inbound.append(
            .event(
                sequence: sequence,
                .selectionNotify(
                    time: transfer.time, requestor: window, selection: selectionAtom, target: transfer.type,
                    property: transfer.property)))
    }

    /// A consumer asks this client's publication, which owns the selection, for text.
    private mutating func consumerAsks() {
        guard let publication = publicationOf[owner] else { return }
        time += 1
        let requestor = X11Window(nextWindow)
        nextWindow += 1
        windows[requestor] = Window(ours: false, propertyChanges: false)
        asks[requestor] = Ask(publication: publication, target: Atoms.utf8)
        inbound.append(
            .event(
                sequence: sequence,
                .selectionRequest(
                    X11SelectionRequest(
                        time: lastChange, owner: owner, requestor: requestor, selection: selectionAtom,
                        target: Atoms.utf8, property: Atoms.metaSelection))))
    }

    /// The consumer whose answer streams into `window` reads the property and deletes it, as ICCCM §2.7.2's requestor
    /// does: the `INCR` property starts the transfer, each chunk is the next of the publication's bytes, and the chunk
    /// of no bytes ends it, every byte read.
    private mutating func consumerTakes(_ window: X11Window) throws {
        guard let stream = streams[window], var target = windows[window],
            let value = target.properties.removeValue(forKey: Atoms.metaSelection)
        else { return }
        windows[window] = target
        time += 1
        let expected: Data
        switch stream.origin {
        case .publication(let id): expected = bytes(of: .publication(id), Atoms.utf8) ?? Data()
        case .mutter(let source): expected = source
        }
        if value.type == Atoms.incr {
            guard stream.offset == 0 else { throw Violation(description: "(a) INCR again mid-transfer into \(window)") }
        } else if value.value.isEmpty {
            guard stream.offset == expected.count else {
                throw Violation(description: "(a) a consumer's transfer ended at \(stream.offset) of \(expected.count)")
            }
            streams[window] = nil
        } else {
            let count = value.value.count
            guard !stream.isOurs || count >= X11IncrementalChunks.chunkBytes && count <= setup.maximumRequestBytes - 28
            else {
                throw Violation(description: "(g) a consumer was sent a chunk of \(count) bytes")
            }
            guard stream.offset + count <= expected.count,
                value.value
                    == expected[expected.startIndex + stream.offset..<expected.startIndex + stream.offset + count]
            else {
                throw Violation(description: "(a) a consumer's chunk at \(stream.offset) is not the publication's")
            }
            streams[window]?.offset += count
        }
        propertyDeleted(window, Atoms.metaSelection)
    }

    /// The consumer whose answer streams into `window` gives it up and asks again into the same property, of whoever
    /// owns the selection now: this client's publication, or Mutter.
    private mutating func consumerReasks(_ window: X11Window) {
        streams[window] = nil
        time += 1
        let request = X11SelectionRequest(
            time: lastChange, owner: owner, requestor: window, selection: selectionAtom, target: Atoms.utf8,
            property: Atoms.metaSelection)
        if let publication = publicationOf[owner] {
            asks[window] = Ask(publication: publication, target: Atoms.utf8)
            inbound.append(.event(sequence: sequence, .selectionRequest(request)))
        } else if owner == Simulation.mutterWindow {
            asks[window] = Ask(publication: nil, target: Atoms.utf8)
            mutterRequests.append(request)
        }
    }

    /// The consumer whose answer streams into `window` exits: its window is destroyed.
    private mutating func consumerDies(_ window: X11Window) {
        guard let target = windows.removeValue(forKey: window) else { return }
        streams[window] = nil
        stalledConsumers.remove(window)
        mutterTransfers[window] = nil
        asks[window] = nil
        time += 1
        if target.structureNotify { inbound.append(.event(sequence: sequence, .destroyNotify(window: window))) }
    }

    // MARK: Replies, as the X11 protocol's encoding lays them out

    private func ownerReply(_ sequence: UInt16, _ owner: X11Window) -> X11Packet {
        var reply = Data(count: 32)
        reply[0] = 1
        put(sequence, at: 2, in: &reply)
        put(owner.rawValue, at: 8, in: &reply)
        return .reply(sequence: sequence, reply)
    }

    private func propertyReply(
        _ sequence: UInt16, type: X11Atom, format: UInt8, after: UInt32, _ value: Data
    ) -> X11Packet {
        let padded = (value.count + 3) / 4 * 4
        var reply = Data(count: 32 + padded)
        reply[0] = 1
        reply[1] = format
        put(sequence, at: 2, in: &reply)
        put(UInt32(padded / 4), at: 4, in: &reply)
        put(type.rawValue, at: 8, in: &reply)
        put(after, at: 12, in: &reply)
        put(UInt32(format == 0 ? 0 : value.count / Int(format / 8)), at: 16, in: &reply)
        reply.replaceSubrange(32..<32 + value.count, with: value)
        return .reply(sequence: sequence, reply)
    }

    private func put<Value: FixedWidthInteger>(_ value: Value, at offset: Int, in data: inout Data) {
        for index in 0..<MemoryLayout<Value>.size {
            data[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index))
        }
    }
}
#endif
