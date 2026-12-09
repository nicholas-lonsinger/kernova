#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaLogging
import KernovaSynchronization

/// One peer's clipboard transfer state, as every surface renders it — the host
/// keeps one per VM, a guest agent one for its host.
///
/// Several producers publish here (a clipboard end, a drop's sender, a drag
/// out), and the report holds every running operation and the last one to
/// finish, while it stands. A refusal belongs to the *peer*, not to the
/// connection that raised it: a service superseded by a reconnect still reports
/// the failures of the pasteboard promises it published, and they land here.
///
/// **A refusal stands from the moment it is recorded**, whatever runs beside
/// it, until a newer refusal replaces it, the user dismisses it
/// (``dismiss(_:)``), or what answers it ends
/// (``answers(_:gesture:startedAt:)``): an operation of the refusal's own
/// gesture, begun after it, that completes or is cancelled — a retry of what
/// failed. An operation of another gesture says nothing about it, whatever
/// started that operation.
///
/// **What is sent lands in the order it was sent.** An operation's
/// publications, and a refusal queued behind them (``queueFinish(_:)``), go
/// through one inbox the main actor applies in the order they were sent,
/// whichever threads sent them; the inbox is the only way an operation's
/// publications reach the reporter. A main-actor call to a public entry point
/// applies at once, ahead of anything the inbox still holds.
///
/// Not `@Observable` — KernovaKit deploys to macOS 12, which has no Observation.
/// It notifies through ``onReportChanged`` instead, and the host mirrors that
/// into an observed property on `VMInstance`.
@MainActor
public final class ClipboardTransferReporter {
    private static let logger = KernovaLogger(
        subsystem: "app.kernova", category: "ClipboardTransfer")

    /// One update that must land in the order it was sent, whatever isolation
    /// sent it, applied as the same-named method applies it.
    enum Delivery: Sendable {
        case gestureBegan
        case running(ClipboardTransferOperation, ClipboardProgressSnapshot, since: Date)
        case finished(ClipboardTransferOperationID, ClipboardTransferFinish)
        case completed(ClipboardTransferGesture, startedAt: Date)
        case retire(ClipboardTransferOperationID)
        case finish(ClipboardTransferFinish)
    }

    nonisolated private let inbox = MainActorInbox()

    /// One live operation and its latest readout.
    ///
    /// Keyed by the operation's minted identity, which outlives it: an
    /// operation that goes away unended retires its entry by that identity
    /// from its `deinit`. The reference is weak, so the readout never keeps a
    /// producer alive; it is only what a Cancel reaches.
    private struct Live {
        let id: ClipboardTransferOperationID
        weak var operation: ClipboardTransferOperation?
        var snapshot: ClipboardProgressSnapshot
        /// When the operation began, which decides the refusals its end answers.
        let since: Date
    }

    /// Every operation that has published a bar and not yet ended.
    private var live: [Live] = []

    /// The last operation to finish, until a later one replaces it, the dwell
    /// retires it, or something answers or dismisses it.
    ///
    /// Every change re-arms the dwell, so a dwell only ever retires the finish it
    /// was armed for.
    private var lastFinish: ClipboardTransferFinish? {
        didSet {
            armDwell()
            let held = refusal
            refusal = lastFinish?.failure == nil ? nil : lastFinish
            if refusal != held { onRefusalChanged?(refusal) }
        }
    }

    /// The refusal that stands: ``ClipboardTransferReport/refusal`` of
    /// ``report``, kept apart so it can be observed without every progress tick.
    public private(set) var refusal: ClipboardTransferFinish?

    /// Called on each distinct value of ``refusal``.
    public var onRefusalChanged: ((ClipboardTransferFinish?) -> Void)?

    /// Whether a repeat of ``lastFinish`` should collapse into it rather than be
    /// announced again.
    ///
    /// Cleared as soon as a later gesture announces itself — ``gestureBegan()``,
    /// or an operation opening a bar — so the same refusal raised by that
    /// gesture is news again. ``gestureBegan()`` covers the gesture that opens
    /// no bar: an operation whose transfers all end inside the reveal gate
    /// publishes no readout at all, and two gestures that each lost a file
    /// would otherwise reach the user as a single message.
    private var absorbsRepeats = false

    /// The armed retirement of a completed or cancelled ``lastFinish``.
    private var dwell: Task<Void, Never>?

    /// How long a completed or cancelled operation stays in the report after it
    /// ends.
    ///
    /// Its bar reads 100 % (or where a cancel stopped it) for a beat rather than
    /// vanishing at 99 %, and the status-item ring stays up across the gap
    /// between two sequentially-fired pasteboard promises, because the next
    /// fire's operation opens its bar inside it.
    public static let dwellSeconds: TimeInterval = 2

    /// What the dwell is measured on.
    nonisolated private let clock: any EngineClock

    /// What every surface renders.
    public private(set) var report: ClipboardTransferReport = .idle

    /// Called on each distinct value of ``report``.
    public var onReportChanged: ((ClipboardTransferReport) -> Void)?

    /// Creates a reporter.
    ///
    /// `nonisolated` so an owner built off the main actor — a test harness, or a
    /// producer's own initializer — can create one; every method on it still
    /// crosses to the main actor.
    public nonisolated init(clock: any EngineClock = makePlatformEngineClock()) {
        self.clock = clock
    }

    // MARK: - Producer entry points

    /// Records that a gesture has begun, so a repeat of what the last one
    /// reported is announced again rather than collapsed into it.
    ///
    /// A gesture says this whether or not it opens a bar: one that opens none —
    /// its transfers all ending inside the reveal gate, or a drag whose items
    /// all turn out to be unreadable, one the channel outlived, one whose offer
    /// never got away — leaves its refusal as the only trace of it, owed the
    /// message the identical refusal before it got. What stands is left alone:
    /// a report an earlier gesture raised is not this one's to clear.
    public func gestureBegan() {
        absorbsRepeats = false
    }

    /// Records a refusal raised without a transfer behind it — a pre-flight
    /// check, a peer error frame, a gesture that never opened a stream.
    public func finish(_ finish: ClipboardTransferFinish) {
        record(finish, startedAt: nil)
    }

    /// Records a refusal as ``finish(_:)`` does, from any thread, behind
    /// everything already sent to the reporter: the last publication of an
    /// operation that has ended included.
    public nonisolated func queueFinish(_ finish: ClipboardTransferFinish) {
        send(.finish(finish))
    }

    /// Records that a transfer of `gesture` begun at `startedAt` delivered
    /// everything it asked for with no readout to dwell on: it clears the
    /// refusal it answers (``answers(_:gesture:startedAt:)``).
    public func completed(_ gesture: ClipboardTransferGesture, startedAt: Date) {
        guard let standing = lastFinish, standing.failure != nil,
            Self.answers(standing, gesture: gesture, startedAt: startedAt)
        else { return }
        clearFinished()
    }

    // MARK: - Inbox

    /// Queues `delivery` behind everything sent before it.
    nonisolated func send(_ delivery: Delivery) {
        inbox.send { self.apply(delivery) }
    }

    private func apply(_ delivery: Delivery) {
        switch delivery {
        case .gestureBegan: gestureBegan()
        case .running(let operation, let snapshot, let since): running(operation, snapshot, since: since)
        case .finished(let id, let finish): finished(id, finish)
        case .completed(let gesture, let startedAt): completed(gesture, startedAt: startedAt)
        case .retire(let id): retire(id)
        case .finish(let finish): self.finish(finish)
        }
    }

    /// Records the running readout `operation` just published.
    private func running(
        _ operation: ClipboardTransferOperation, _ snapshot: ClipboardProgressSnapshot, since: Date
    ) {
        if let index = live.firstIndex(where: { $0.id == operation.id }) {
            live[index].snapshot = snapshot
        } else {
            live.append(Live(id: operation.id, operation: operation, snapshot: snapshot, since: since))
        }
        absorbsRepeats = false
        recompute()
    }

    /// Records the finished report of the operation `id` names.
    private func finished(_ id: ClipboardTransferOperationID, _ finish: ClipboardTransferFinish) {
        let since = live.first { $0.id == id }?.since
        remove(id)
        record(finish, startedAt: since)
    }

    /// Drops the operation `id` names from the readout without a finished
    /// report — what an operation that goes away unended sends.
    private func retire(_ id: ClipboardTransferOperationID) {
        remove(id)
        recompute()
    }

    // MARK: - Surface entry points

    /// Cancels the operation `id` names (``ClipboardTransferOperation/requestCancel()``),
    /// reporting whether a live one was cancelled.
    ///
    /// The readout is the only handle the user has on a transfer, so a Cancel on
    /// it must reach *that* operation and no other. The identity comes off the
    /// readout the surface rendered, which is what keeps the click honest while
    /// several operations run at once.
    @discardableResult
    public func cancel(_ id: ClipboardTransferOperationID) -> Bool {
        live.first(where: { $0.id == id })?.operation?.requestCancel() ?? false
    }

    /// Drops `finish`, the finish a surface rendered, when it is still the one
    /// that stands — the user dismissing it. One recorded since stays.
    public func dismiss(_ finish: ClipboardTransferFinish) {
        guard lastFinish == finish else { return }
        clearFinished()
    }

    // MARK: - Private

    private func remove(_ id: ClipboardTransferOperationID) {
        live.removeAll { $0.id == id }
    }

    /// Drops the finished report, leaving the running ones alone.
    private func clearFinished() {
        guard lastFinish != nil else { return }
        lastFinish = nil
        absorbsRepeats = false
        recompute()
    }

    /// Installs `finish` as the standing report, absorbing a repeat of the same
    /// news.
    ///
    /// The N pasteboard fires of one refused multi-file paste each report the
    /// same refusal, and one message is what the user is owed. A gesture
    /// announced in between is a later one, so its repeat is announced again.
    ///
    /// `startedAt` is when the finishing operation began: a finish that did not
    /// fail installs itself over a standing refusal only where it answers it.
    private func record(_ finish: ClipboardTransferFinish, startedAt: Date?) {
        if absorbsRepeats, let standing = lastFinish, standing.isSameNews(as: finish) {
            recompute()
            return
        }
        if let standing = lastFinish, standing.failure != nil, finish.failure == nil,
            !Self.answers(standing, gesture: finish.gesture, startedAt: startedAt)
        {
            recompute()
            return
        }
        lastFinish = finish
        absorbsRepeats = true
        if let line = finish.logLine {
            Self.logger.log(.notice, "\(line, privacy: .public)")
        }
        recompute()
    }

    /// Whether a transfer of `gesture` begun at `startedAt` that ended without
    /// failing — completed or cancelled — answers the refusal `standing`: only
    /// one of its own gesture recorded before it began, which it retried. It
    /// says nothing of another gesture's refusal, nor of one that failed while
    /// it ran; one with no start answers none.
    static func answers(
        _ standing: ClipboardTransferFinish, gesture: ClipboardTransferGesture, startedAt: Date?
    ) -> Bool {
        guard let startedAt else { return false }
        return standing.gesture == gesture && standing.date < startedAt
    }

    /// Rebuilds ``report`` and notifies when it changed.
    private func recompute() {
        let next = ClipboardTransferReport(running: live.map(\.snapshot), finished: lastFinish)
        guard next != report else { return }
        report = next
        onReportChanged?(next)
    }

    /// Arms the retirement of a completed or cancelled ``lastFinish``, calling
    /// off the one armed for the finish it replaced.
    ///
    /// A failure never dwells: it stands until something answers, replaces or
    /// dismisses it.
    private func armDwell() {
        dwell?.cancel()
        dwell = nil
        guard let finish = lastFinish, finish.failure == nil else { return }
        dwell = clock.schedule(after: Self.dwellSeconds) { @MainActor [weak self] in
            guard !Task.isCancelled, let self, self.lastFinish == finish else { return }
            self.clearFinished()
        }
    }
}
