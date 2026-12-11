#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaLogging
import KernovaSynchronization

/// Identity of one ``ClipboardTransferOperation``.
///
/// Carried on every readout, so a surface's Cancel reaches the operation that
/// readout was rendered for and no other — the readout is the only handle the
/// user has on a transfer, and several run at once.
///
/// A minted counter rather than the object's address: an address is reused once
/// the operation it named is gone, and a surface holding the readout it last
/// rendered would then cancel a stranger. Ordered by minting: an operation
/// started later compares greater.
public struct ClipboardTransferOperationID: Hashable, Comparable, Sendable {
    private static let lastMinted = Locked<UInt64>(0)

    private let value: UInt64

    private init(value: UInt64) { self.value = value }

    /// Mints an identity nothing else holds. The counter starts above
    /// ``unattached``, so a minted identity never collides with it.
    public init() {
        value = Self.lastMinted.withLock {
            $0 &+= 1
            return $0
        }
    }

    /// The identity of a readout no operation produced — a snapshot a test or a
    /// preview built by hand. Cancelling it reaches nothing, which is the point:
    /// there is nothing behind it to stop.
    public static let unattached = ClipboardTransferOperationID(value: 0)

    /// Whether `lhs` was minted before `rhs`.
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.value < rhs.value }
}

/// One user-visible clipboard operation, aggregating every transfer it makes
/// into the single readout each progress surface renders.
///
/// **One operation per object; the object is the identity.** Its bar climbs
/// once whether its transfers run sequentially or concurrently, it shows nothing
/// until its reveal timer has fired `revealDelay` after it began — then at once
/// while it still waits on its first transfer or has one in flight, else at its
/// next event, so an operation that finishes inside the gate never flashes UI,
/// and one that waits shows that it does — and it publishes exactly one terminal
/// to its ``ClipboardTransferReporter``.
///
/// **Each operation is a gesture of its own.** It announces itself to the
/// reporter as it starts (``ClipboardTransferReporter/gestureBegan()``), ahead of
/// every publication of its own, so a refusal it raises that repeats one recorded
/// before it began is announced again; and a completion inside the reveal gate,
/// which publishes no readout, still answers the refusal of its gesture that
/// stood before it began (``ClipboardTransferReporter/completed(_:startedAt:)``).
///
/// Lock-based rather than `@MainActor`: stream lanes drive it from any thread.
public final class ClipboardTransferOperation: Sendable {
    /// How long an operation must have been running before its progress shows.
    ///
    /// Uniform across every passive surface; the status item's callout, which
    /// shows itself unsummoned, carries its own much stricter gate in
    /// `ClipboardProgressAutoReveal`.
    public static let defaultRevealDelay: TimeInterval = 0.3

    /// How long an operation may sit with nothing in flight before
    /// ``finishWhenIdle()`` calls it over.
    public static let defaultIdleGap: TimeInterval = 2.0

    /// How an owner ends an operation; a Cancel ends it through
    /// ``endCancelledIfLive()``.
    public enum Terminal: Sendable {
        case completed
        case failed(ClipboardTransferFailure)
    }

    /// How an operation ended.
    private enum Ending: Sendable {
        case completed
        case cancelled
        case failed(ClipboardTransferFailure)

        init(_ terminal: Terminal) {
            switch terminal {
            case .completed: self = .completed
            case .failed(let failure): self = .failed(failure)
            }
        }
    }

    /// What a readout shows of an operation beyond its counts.
    private enum Phase: Sendable {
        /// None of its transfers has begun: it waits on the far side.
        case waiting
        /// One of its transfers has begun.
        case moving
    }

    /// What a readout measures an operation's progress in.
    private enum Measure: Sendable {
        /// Bytes, its owner knowing them up front.
        case bytes
        /// Files until every transfer it expects has begun and either was estimated or declared its whole size as it
        /// crossed — a file's first entry does, a folder's entries each declare their own — then bytes.
        case bytesOnceDeclared
        /// Files alone, and no name: a concealed offer's, whose readout must not say how long a password is.
        case filesAlone
    }

    private struct UnitState {
        /// What its owner estimated this transfer moves.
        let estimate: UInt64
        /// The most its landing has declared it carries.
        var declared: UInt64 = 0
        /// Whether what its landing declared is all it carries.
        var declaredWhole = false
        /// The most its landing has reported landed.
        var landed: UInt64 = 0
        var completed = false
        /// Its owner's name for it, else the one its landing declared.
        var name: String?

        /// Whether its size is known: estimated, or declared whole.
        var knowsSize: Bool { estimate > 0 || declaredWhole }

        /// What this transfer is expected to move: the larger of its estimate
        /// and what its landing declared, so it never lowers.
        var expected: UInt64 { max(estimate, declared) }

        /// Bytes this transfer has moved: all it expected once it completed,
        /// what its landing reported before.
        var observed: UInt64 { completed ? expected : min(landed, expected) }
    }

    /// What an event resolved under the lock: the publication ``update(_:)``
    /// sends there, and the records it makes once the lock is released,
    /// since an `os_log` under the lock would put every event behind it.
    private struct Outcome {
        var call: ReporterCall?
        var logs: [LogEvent] = []
    }

    /// One publication to the reporter, resolved under the lock.
    private enum ReporterCall: Sendable {
        case running(ClipboardProgressSnapshot, since: Date)
        case ended(ClipboardTransferEnd)
        case refused(ClipboardTransferRefusal)
        /// A completion inside the reveal gate, of an operation begun then.
        case completedUnseen(startedAt: Date)
    }

    private enum LogEvent: Sendable {
        case revealed(elapsed: TimeInterval, bytes: String)
        case ended(terminal: String, elapsed: TimeInterval, bytes: String, revealed: Bool)
    }

    private static let logger = KernovaLogger(
        subsystem: "app.kernova", category: "ClipboardTransfer")

    // MARK: - Identity

    /// What every readout of this operation names it by.
    private struct Header: Sendable {
        let id: ClipboardTransferOperationID
        let gesture: ClipboardTransferGesture
        let direction: ClipboardProgressSnapshot.Direction
        let peerName: String
        let isCancellable: Bool
        /// When the operation began, in wall-clock terms, against which a
        /// refusal's date decides whether its end answers it.
        let startedDate: Date
    }

    private let header: Header

    /// What a surface cancels this operation by.
    public var id: ClipboardTransferOperationID { header.id }

    /// Whether its readout has been shown: the reveal gate has passed and a readout was published, the `revealed`
    /// its end's record carries.
    public var isRevealed: Bool { state.withLock { $0.revealed } }

    // MARK: - Injected seams

    private let idleGap: TimeInterval
    /// What the reveal gate, the readout's timings and the idle terminal are
    /// measured on.
    private let clock: any EngineClock
    /// Stops what this operation measures, when it can be cancelled at all. `nil`
    /// is what leaves the readout without a Cancel button.
    private let onCancelRequested: (@MainActor @Sendable (ClipboardTransferOperation) -> Bool)?
    private let reporter: ClipboardTransferReporter

    // MARK: - Locked state

    /// What the readout is built from; every event changes it in one `withLock`.
    private struct State: Sendable {
        let startedAt: EngineInstant
        /// Floor for the denominator — what the whole operation advertised before
        /// any transfer began. Units revise the figure upward, never below this.
        /// A completed operation lets both floors go: its last readout states
        /// what its transfers moved, which is all a reader that asked for only
        /// some of what was offered asked for.
        private(set) var expectedBytes: UInt64
        /// What the readout measures progress in.
        let measure: Measure
        /// How many units do not know their size.
        private var unsizedUnits = 0
        /// Floor for the file count, so a drop's bar counts every dropped file
        /// rather than each in turn.
        private(set) var expectedItems: Int
        private(set) var units: [UInt64: UnitState] = [:]
        /// Bytes moved across the whole operation.
        ///
        /// A running sum rather than a reduction over `units` on demand: both
        /// totals are read on *every* event, and a folder paste holds one unit per
        /// file, so reducing would scale the hot path with the tree's size.
        private(set) var transferredBytes: UInt64 = 0
        /// Bytes the units expect to move; see `transferredBytes`.
        private(set) var declaredBytes: UInt64 = 0
        var completedCount = 0
        /// What the owner last recorded its transfers did not deliver, which a
        /// terminal that would complete reports instead.
        var shortfall: ClipboardTransferFailure?
        /// Transfers currently in flight, in the order they began; the readout
        /// names the most recently begun one.
        var activeUnits: [UInt64] = []
        /// Last file seen streaming, kept so the readout still names something
        /// during the gap between two transfers.
        var lastActiveName: String?
        /// Whether the operation has run `revealDelay`: open from the start for a
        /// delay of none, else opened by its reveal timer firing and nothing else,
        /// so no second reading of a clock can veto it.
        var gateOpen: Bool
        /// The phase the last published readout showed; `nil` until one is on
        /// screen, which the terminal must then clear.
        private(set) var publishedPhase: Phase?
        /// Whether the last published readout measured bytes.
        private var publishedBytesKnown = false
        var isFinished = false
        /// The armed reveal at `revealDelay`, which any terminal cancels under the
        /// lock.
        var revealTimer: Task<Void, Never>?
        /// The armed idle terminal, `nil` while none is.
        ///
        /// A transfer beginning, or any terminal, cancels it under the lock, and
        /// the terminal acts only if it takes the lock uncancelled — so one armed
        /// before a transfer began can never complete the operation.
        var idleTerminal: Task<Void, Never>?
        /// This operation's share of the republish-rate bound — the aggregate is
        /// a single byte stream even when several transfers feed it.
        var coalescer = FetchProgressCoalescer()
        var rate = TransferRateEstimator()

        init(startedAt: EngineInstant, expectedBytes: UInt64?, expectedItems: Int, concealed: Bool, gateOpen: Bool) {
            self.startedAt = startedAt
            self.gateOpen = gateOpen
            self.expectedBytes = expectedBytes ?? 0
            measure = concealed ? .filesAlone : expectedBytes == nil ? .bytesOnceDeclared : .bytes
            self.expectedItems = expectedItems
        }

        /// Whether the readout measures bytes: once every transfer the operation expects knows its size, unless its
        /// owner knew them up front or the operation is concealed.
        var bytesKnown: Bool {
            switch measure {
            case .bytes: true
            case .filesAlone: false
            case .bytesOnceDeclared: !units.isEmpty && unsizedUnits == 0 && units.count >= expectedItems
            }
        }

        /// The denominator: what the units declare, never below what the
        /// operation advertised up front.
        var totalBytes: UInt64 { max(declaredBytes, expectedBytes) }

        /// Installs one transfer's state, keeping the running sums in step.
        mutating func setUnit(_ id: UInt64, _ state: UnitState) {
            let previous = units[id]
            declaredBytes = declaredBytes &- (previous?.expected ?? 0) &+ state.expected
            transferredBytes = transferredBytes &- (previous?.observed ?? 0) &+ state.observed
            unsizedUnits += (state.knowsSize ? 0 : 1) - (previous.map { $0.knowsSize ? 0 : 1 } ?? 0)
            units[id] = state
        }

        /// Starts transfer `id` over from its estimate: a transfer that begins
        /// again after it ended lands everything afresh, so neither what the
        /// earlier attempt landed nor what it declared counts. The readout may
        /// fall back with it, and its next update past the new count is
        /// forwarded at once.
        mutating func restart(_ id: UInt64) {
            guard var unit = units[id], unit.landed > 0 || unit.declared > 0 || unit.completed else { return }
            if unit.completed { completedCount -= 1 }
            unit.landed = 0
            unit.declared = 0
            unit.declaredWhole = false
            unit.completed = false
            setUnit(id, unit)
            coalescer.rebase(bytesTransferred: progress.done)
        }

        /// Calls off the armed idle terminal.
        mutating func cancelIdleTerminal() {
            idleTerminal?.cancel()
            idleTerminal = nil
        }

        /// Calls off the armed idle terminal and the armed reveal: what every
        /// terminal does.
        mutating func cancelTimers() {
            cancelIdleTerminal()
            revealTimer?.cancel()
            revealTimer = nil
        }

        /// Whether the reveal at `revealDelay` shows the readout: while the
        /// operation waits on its first transfer or has one in flight, not in the
        /// gap after its transfers ended, which its next transfer or its terminal
        /// ends.
        var revealsUnprompted: Bool { !isFinished && !revealed && (units.isEmpty || !isIdle) }

        /// Whether a readout is on screen.
        var revealed: Bool { publishedPhase != nil }

        /// What the readout shows beyond its counts: waiting until a transfer
        /// has begun.
        var phase: Phase { units.isEmpty ? .waiting : .moving }

        /// Whether nothing is in flight.
        var isIdle: Bool { activeUnits.isEmpty }

        /// The files the operation expects to transfer.
        var fileCount: Int { max(units.count, expectedItems) }

        /// How far the operation has come, in the measure it knows: bytes, or
        /// files unless ``bytesKnown``.
        var progress: (done: UInt64, total: UInt64) {
            bytesKnown ? (transferredBytes, totalBytes) : (UInt64(completedCount), UInt64(fileCount))
        }

        /// What a record says of the bytes moved.
        var loggedBytes: String {
            ClipboardProgressLogFormat.logBytes(transferred: transferredBytes, total: totalBytes, known: bytesKnown)
        }

        /// Decides whether this event, sampled at `now`, may reach the UI, then
        /// resolves what to publish.
        ///
        /// A change of ``phase`` or of what progress is measured in from what is
        /// on screen — the reveal included — is published at once; the counts within a phase ride the coalescer,
        /// the per-file counter included, since a folder can complete thousands
        /// of small files faster than a screen is worth repainting. The final
        /// update is never lost: the throttle's final-chunk rule always admits the
        /// update that reaches the total.
        mutating func resolve(at now: EngineInstant, header: Header) -> Outcome {
            let elapsed = startedAt.seconds(to: now)
            if bytesKnown { rate.record(bytes: transferredBytes, seconds: elapsed) }
            let progress = self.progress
            guard gateOpen else { return Outcome() }

            var logs: [LogEvent] = []
            let admits: Bool
            if publishedPhase != phase || publishedBytesKnown != bytesKnown {
                if !revealed { logs.append(.revealed(elapsed: elapsed, bytes: loggedBytes)) }
                publishedPhase = phase
                publishedBytesKnown = bytesKnown
                // The change bypassed the throttle, so its watermarks must still
                // reflect what just went on screen — otherwise the next update
                // would measure its delta from a count already shown.
                coalescer.markForwarded(bytesTransferred: progress.done, at: now)
                admits = true
            } else {
                admits = coalescer.shouldForward(
                    bytesTransferred: progress.done, totalBytes: progress.total, at: now)
            }
            if let current = activeUnits.last, let name = units[current]?.name {
                lastActiveName = name
            }
            guard admits else { return Outcome(logs: logs) }
            return Outcome(
                call: .running(snapshot(at: now, header: header, ended: false), since: header.startedDate), logs: logs)
        }

        /// Resolves a terminal reached at `now`.
        mutating func finish(_ terminal: Ending, at now: EngineInstant, header: Header) -> Outcome {
            guard !isFinished else { return Outcome() }
            isFinished = true
            cancelTimers()
            let ending: ClipboardTransferEnd.Ending
            switch terminal {
            case .completed:
                if let shortfall { return refused(shortfall, at: now, header: header) }
                expectedBytes = 0
                expectedItems = 0
                ending = .completed
            case .cancelled:
                ending = .cancelled
            case .failed(let failure):
                return refused(failure, at: now, header: header)
            }
            let logs: [LogEvent] = [ended(ending == .completed ? "completed" : "cancelled", at: now)]
            // A completion nobody saw has no readout to show, and a cancel needs
            // one to be clicked.
            guard revealed else {
                guard ending == .completed else { return Outcome(logs: logs) }
                return Outcome(call: .completedUnseen(startedAt: header.startedDate), logs: logs)
            }
            let end = ClipboardTransferEnd(ending: ending, final: snapshot(at: now, header: header, ended: true))
            return Outcome(call: .ended(end), logs: logs)
        }

        /// Resolves a terminal that failed with `failure`: reported whether or not a bar ever appeared, since a
        /// refusal is owed an answer.
        private func refused(_ failure: ClipboardTransferFailure, at now: EngineInstant, header: Header) -> Outcome {
            let refusal = ClipboardTransferRefusal(gesture: header.gesture, failure: failure, peerName: header.peerName)
            return Outcome(call: .refused(refusal), logs: [ended("failed", at: now)])
        }

        /// Ends the operation without a finished report: whether a readout it
        /// published stands to be retired, and the record.
        mutating func abandon(at now: EngineInstant) -> (retires: Bool, logs: [LogEvent]) {
            guard !isFinished else { return (false, []) }
            isFinished = true
            cancelTimers()
            return (revealed, [ended("abandoned", at: now)])
        }

        /// The readout at `now`; one that has `ended` moves no more, so it has
        /// no speed and no time left.
        func snapshot(at now: EngineInstant, header: Header, ended: Bool) -> ClipboardProgressSnapshot {
            let total = totalBytes
            let measuresRate = bytesKnown && !ended
            return ClipboardProgressSnapshot(
                direction: header.direction,
                peerName: header.peerName,
                currentItemName: lastActiveName,
                filesCompleted: completedCount,
                fileCount: fileCount,
                bytesTransferred: min(transferredBytes, total),
                totalBytes: total,
                bytesPerSecond: measuresRate ? rate.bytesPerSecond : nil,
                secondsRemaining: measuresRate
                    ? rate.secondsRemaining(bytes: transferredBytes, total: total) : nil,
                gesture: header.gesture,
                elapsedSeconds: max(0, startedAt.seconds(to: now)),
                isCancellable: header.isCancellable,
                operationID: header.id, bytesKnown: bytesKnown, hasBegun: phase == .moving)
        }

        func ended(_ terminal: String, at now: EngineInstant) -> LogEvent {
            .ended(
                terminal: terminal, elapsed: max(0, startedAt.seconds(to: now)), bytes: loggedBytes,
                revealed: revealed)
        }
    }

    private let state: Locked<State>

    // MARK: - Init

    /// Starts measuring one operation, publishing to `reporter`.
    ///
    /// `expectedBytes`/`expectedItems` are a **floor** for the denominator, for
    /// an operation that knows up front what may be asked of it (a drop, a
    /// paste's files); units revise it upward as they are declared, and the
    /// completed readout drops it. `expectedBytes` nil is an operation that
    /// does not know its bytes up front: its readout counts files until every
    /// transfer it expects knows its size, as estimated or as its landing
    /// declares it whole. A `concealed` one counts files alone, and names none.
    ///
    /// `onCancelRequested` is the owner's Cancel, and is what puts a Cancel
    /// affordance on the readout. It runs on the main actor for each Cancel
    /// clicked on the readout (``requestCancel()``), handed this operation: it
    /// decides whether to cancel, ends the operation through
    /// ``endCancelledIfLive()`` where it commits that, stops what the operation
    /// measures, and returns whether it cancelled.
    public init(
        gesture: ClipboardTransferGesture,
        direction: ClipboardProgressSnapshot.Direction,
        peerName: String,
        expectedBytes: UInt64? = 0,
        expectedItems: Int = 0,
        concealed: Bool = false,
        revealDelay: TimeInterval = ClipboardTransferOperation.defaultRevealDelay,
        idleGap: TimeInterval = ClipboardTransferOperation.defaultIdleGap,
        clock: any EngineClock = makePlatformEngineClock(),
        onCancelRequested: (@MainActor @Sendable (ClipboardTransferOperation) -> Bool)? = nil,
        reporter: ClipboardTransferReporter
    ) {
        self.header = Header(
            id: ClipboardTransferOperationID(), gesture: gesture, direction: direction,
            peerName: peerName, isCancellable: onCancelRequested != nil, startedDate: Date())
        self.idleGap = idleGap
        self.clock = clock
        self.onCancelRequested = onCancelRequested
        self.reporter = reporter
        self.state = Locked(
            State(
                startedAt: clock.now, expectedBytes: expectedBytes, expectedItems: expectedItems,
                concealed: concealed, gateOpen: revealDelay <= 0))
        // Sent ahead of every publication of this operation's, through the same inbox.
        reporter.send(.gestureBegan)
        state.withLock { state in
            state.revealTimer = clock.schedule(after: revealDelay) { [weak self] in self?.revealTimerFired() }
        }
    }

    /// The `expectedBytes` floor of an operation that may move items of these size estimates: their sum,
    /// saturating, or nil — unknown up front — when any is 0, which may mean unknown as well as empty.
    public static func expectedBytes(estimates: [UInt64]) -> UInt64? {
        guard !estimates.contains(0) else { return nil }
        return estimates.reduce(0) { $0.saturatingAdding($1) }
    }

    /// Retires a readout its owner let go of without a terminal.
    ///
    /// The reporter holds the operation weakly, so without this the last bar
    /// an unended operation published would stand on every surface for good.
    /// Every earlier publication was sent while something held `self`, so the
    /// retire is sent after all of them and is the last word.
    deinit {
        let (retires, logs) = state.withLock { $0.abandon(at: clock.now) }
        for event in logs { log(event) }
        guard retires else { return }
        reporter.send(.retire(header.id))
    }

    // MARK: - Transfer events

    /// Records that one of this operation's transfers started, declaring it if
    /// this is the first the operation has heard of it, and returns whether it
    /// did: false once the operation has ended. One that begins again after it
    /// ended starts over from its estimate, what its earlier attempt landed and
    /// declared no longer counted.
    @discardableResult
    public func unitBegan(id: UInt64, expectedBytes: UInt64 = 0, name: String? = nil) -> Bool {
        apply(id: id, declaring: UnitState(estimate: expectedBytes, name: name)) { state, unit in
            if !state.activeUnits.contains(unit) {
                state.restart(unit)
                state.activeUnits.append(unit)
            }
            state.lastActiveName = state.units[unit]?.name ?? state.lastActiveName
            // A transfer in flight means the operation isn't idle: call off the
            // terminal armed for the gap this transfer just filled.
            state.cancelIdleTerminal()
        }
    }

    /// Records how far one transfer's landing has come: `landed` bytes of the
    /// `declared` its entries carry so far, both cumulative, `declaredWhole`
    /// once `declared` is all it carries. The transfer's denominator is the
    /// larger of `declared` and its estimate. `name`, the one its landing
    /// declares, names a transfer its owner named none.
    ///
    /// Leaves the transfer in flight: only its owner ends it.
    public func unitProgressed(
        id: UInt64, landed: UInt64, declared: UInt64, declaredWhole: Bool = false, name: String? = nil
    ) {
        apply(id: id, declaring: nil) { state, unit in
            guard var unitState = state.units[unit] else { return }
            unitState.declared = max(unitState.declared, declared)
            unitState.landed = max(unitState.landed, landed)
            if state.measure != .filesAlone {
                unitState.declaredWhole = unitState.declaredWhole || declaredWhole
                unitState.name = unitState.name ?? name
            }
            state.setUnit(unit, unitState)
        }
    }

    /// Records one transfer's terminal, crediting a successful one in full.
    public func unitEnded(id: UInt64, succeeded: Bool) {
        apply(id: id, declaring: nil) { state, unit in
            state.activeUnits.removeAll { $0 == unit }
            guard succeeded, var unitState = state.units[unit], !unitState.completed else { return }
            unitState.completed = true
            state.completedCount += 1
            state.setUnit(unit, unitState)
        }
    }

    /// Records what this operation's transfers did not deliver, as its owner
    /// accounts for it now: a terminal that would complete the operation — its
    /// idle gap's, or its owner's — ends it failed with the latest one recorded.
    ///
    /// A failed transfer still ends through ``unitEnded(id:succeeded:)``.
    public func recordShortfall(_ failure: ClipboardTransferFailure) {
        state.withLock { state in
            guard !state.isFinished else { return }
            state.shortfall = failure
        }
    }

    // MARK: - Terminals

    /// Ends the operation, publishing its finished report.
    ///
    /// For a caller that owns the loop. Returns whether this call ended it: a
    /// second terminal is dropped, as later events are.
    /// `.completed` reports a shortfall ``recordShortfall(_:)`` recorded instead. A
    /// completed operation ending inside the reveal gate publishes no readout, so
    /// an operation nobody saw never flashes UI, though it still answers the
    /// refusal of its gesture that stood before it began; a `.failed` one always
    /// reports, since a refusal is owed an answer whether or not a bar was on
    /// screen.
    @discardableResult
    public func finish(_ terminal: Terminal) -> Bool {
        var ended = false
        update { state in
            ended = !state.isFinished
            return state.finish(Ending(terminal), at: clock.now, header: header)
        }
        return ended
    }

    /// Arms the idle terminal: the operation completes `idleGap` after its last
    /// transfer ends if nothing has begun since, and its owner still holds it —
    /// one let go of first retires its readout instead.
    ///
    /// For an operation whose transfers something else asks for — a paste's
    /// app, a drag's destination — where nothing tells this side it has stopped
    /// asking. Nothing in flight is not "finished" — a multi-file paste is
    /// walked one file at a time, so the gap between two of them looks exactly
    /// like the end, and this gap is what tells them apart.
    public func finishWhenIdle() {
        state.withLock { state in
            guard !state.isFinished, state.isIdle, state.idleTerminal == nil else { return }
            state.idleTerminal = clock.schedule(after: idleGap) { [weak self] in
                self?.idleTerminalFired()
            }
        }
    }

    /// A Cancel on this operation's readout: hands it to the owner, which decides
    /// and stops what the operation measures, and returns whether it cancelled
    /// anything. One that nothing can stop is left alone.
    @MainActor
    @discardableResult
    public func requestCancel() -> Bool {
        onCancelRequested?(self) ?? false
    }

    /// Ends the operation `cancelled`, at what had arrived, when it has not
    /// ended yet; whether it did.
    ///
    /// The owner's Cancel calls it where it commits the Cancel — under whatever
    /// orders the starts of its transfers — so no transfer starts between the
    /// operation ending and the owner stopping.
    public func endCancelledIfLive() -> Bool {
        var cancelled = false
        update { state in
            guard !state.isFinished else { return Outcome() }
            cancelled = true
            return state.finish(.cancelled, at: clock.now, header: header)
        }
        return cancelled
    }

    // MARK: - Event plumbing

    /// Shared event path; whether the event was recorded.
    ///
    /// `declaring` is non-nil only for `unitBegan`, the one event allowed to
    /// introduce a transfer. Progress and terminals for an unknown transfer are
    /// dropped: one landing after the operation ended must never mint a new unit,
    /// since nothing would arm a terminal for it.
    @discardableResult
    private func apply(
        id: UInt64, declaring declared: UnitState?, _ mutate: (inout State, UInt64) -> Void
    ) -> Bool {
        var recorded = false
        update { state in
            guard !state.isFinished else { return Outcome() }
            if state.units[id] == nil {
                guard let declared else { return Outcome() }
                state.setUnit(id, declared)
            }
            recorded = true
            mutate(&state, id)
            return state.resolve(at: clock.now, header: header)
        }
        return recorded
    }

    /// Opens the reveal gate, the operation having run `revealDelay`, and shows
    /// the readout now when it ``State/revealsUnprompted``.
    ///
    /// Runs on the reveal's own task, so a terminal that landed first is what
    /// `Task.isCancelled` reads under the lock.
    private func revealTimerFired() {
        update { state in
            guard !Task.isCancelled, !state.isFinished else { return Outcome() }
            state.gateOpen = true
            guard state.revealsUnprompted else { return Outcome() }
            return state.resolve(at: clock.now, header: header)
        }
    }

    /// Completes the operation once it has stayed idle for the whole gap.
    ///
    /// Runs on the idle terminal's own task, so a cancel that landed first is
    /// what `Task.isCancelled` reads under the lock.
    private func idleTerminalFired() {
        update { state in
            guard !Task.isCancelled else { return Outcome() }
            return state.finish(.completed, at: clock.now, header: header)
        }
    }

    /// Changes the state as `change` does under the lock, sending there the
    /// publication it resolves, and makes its records once the lock is
    /// released.
    ///
    /// Each publication is sent to the reporter's inbox under the lock that
    /// ordered the change it publishes, and the inbox applies them in the order
    /// sent: the reporter hears every publication in the order the state
    /// changed, whichever threads changed it, and none after the terminal's.
    private func update(_ change: (inout State) -> Outcome) {
        let logs = state.withLock { state -> [LogEvent] in
            let outcome = change(&state)
            if let call = outcome.call { send(call) }
            return outcome.logs
        }
        for event in logs { log(event) }
    }

    /// Sends `call` to the reporter; only ``update(_:)`` calls it, under the
    /// lock.
    private func send(_ call: ReporterCall) {
        switch call {
        case .running(let snapshot, let since):
            reporter.send(.running(self, snapshot, since: since))
        case .ended(let end):
            reporter.send(.ended(header.id, end))
        case .refused(let refusal):
            reporter.send(.refused(header.id, refusal))
        case .completedUnseen(let startedAt):
            reporter.send(.completed(header.gesture, startedAt: startedAt))
        }
    }

    // MARK: - Records

    private func log(_ event: LogEvent) {
        switch event {
        case .revealed(let elapsed, let bytes):
            Self.logger.log(
                .notice,
                "\(String(describing: self.header.gesture), privacy: .public) \(String(describing: self.header.direction), privacy: .public) '\(self.header.peerName, privacy: .public)' revealed at \(ClipboardProgressLogFormat.logSeconds(elapsed), privacy: .public) — \(bytes, privacy: .public)"
            )
        case .ended(let terminal, let elapsed, let bytes, let revealed):
            Self.logger.log(
                .notice,
                "\(String(describing: self.header.gesture), privacy: .public) \(String(describing: self.header.direction), privacy: .public) '\(self.header.peerName, privacy: .public)' \(terminal, privacy: .public) after \(ClipboardProgressLogFormat.logSeconds(elapsed), privacy: .public) — \(bytes, privacy: .public), revealed=\(revealed, privacy: .public)"
            )
        }
    }
}
