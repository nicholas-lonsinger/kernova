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
/// out), and the report holds every running operation, each one that completed
/// or was cancelled for ``dwellSeconds`` after it ended, and the refusal that
/// stands. A refusal belongs to the *peer*, not to the connection that raised
/// it: a service superseded by a reconnect still reports the failures of the
/// pasteboard promises it published, and they land here.
///
/// **A refusal stands from the moment it is recorded**, whatever runs or ends
/// beside it, until a newer refusal replaces it, the user dismisses it
/// (``dismiss(_:)``), or what answers it ends
/// (``answers(_:gesture:startedAt:)``): an operation of the refusal's own
/// gesture, begun after it, that completes or is cancelled — a retry of what
/// failed. An operation of another gesture says nothing about it, whatever
/// started that operation.
///
/// **What is sent lands in the order it was sent.** An operation's
/// publications, and a refusal queued behind them (``queueRefusal(_:)``), go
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
        case ended(ClipboardTransferOperationID, ClipboardTransferEnd)
        /// A refusal, of the operation it names when one raised it.
        case refused(ClipboardTransferOperationID?, ClipboardTransferRefusal)
        case completed(ClipboardTransferGesture, startedAt: Date)
        case retire(ClipboardTransferOperationID)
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

    /// Every operation that completed or was cancelled in the last
    /// ``dwellSeconds``, in the order they ended; each leaves when its own dwell
    /// passes.
    private var ended: [ClipboardTransferEnd] = []

    /// The refusal that stands, and whether a repeat of it collapses into it.
    private struct Standing {
        let refusal: ClipboardTransferRefusal
        /// Whether a repeat of ``refusal`` collapses into it rather than being
        /// announced again.
        ///
        /// Cleared as soon as a later gesture announces itself — ``gestureBegan()``,
        /// or an operation opening a bar — so the same refusal raised by that
        /// gesture is news again. ``gestureBegan()`` covers the gesture that opens
        /// no bar: an operation whose transfers all end inside the reveal gate
        /// publishes no readout at all, and two gestures that each lost a file
        /// would otherwise reach the user as a single message.
        var absorbsRepeats = true
    }

    private var standing: Standing?

    /// Called after ``report`` changes to hold a different
    /// ``ClipboardTransferReport/refusal``, with that refusal.
    public var onRefusalChanged: ((ClipboardTransferRefusal?) -> Void)?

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
        standing?.absorbsRepeats = false
    }

    /// Records a refusal raised without a transfer behind it — a pre-flight
    /// check, a peer error frame, a gesture that never opened a stream.
    public func refuse(_ refusal: ClipboardTransferRefusal) {
        refused(nil, refusal)
    }

    /// Records a refusal as ``refuse(_:)`` does, from any thread, behind
    /// everything already sent to the reporter: the last publication of an
    /// operation that has ended included.
    public nonisolated func queueRefusal(_ refusal: ClipboardTransferRefusal) {
        send(.refused(nil, refusal))
    }

    /// Records that a transfer of `gesture` begun at `startedAt` delivered
    /// everything it asked for with no readout to dwell on: it clears the
    /// refusal it answers (``answers(_:gesture:startedAt:)``).
    public func completed(_ gesture: ClipboardTransferGesture, startedAt: Date) {
        clearRefusal(answeredBy: gesture, startedAt: startedAt)
        recompute()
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
        case .ended(let id, let end): ended(id, end)
        case .refused(let id, let refusal): refused(id, refusal)
        case .completed(let gesture, let startedAt): completed(gesture, startedAt: startedAt)
        case .retire(let id): retire(id)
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
        standing?.absorbsRepeats = false
        recompute()
    }

    /// Records that the operation `id` names completed or was cancelled: it
    /// stays in the report for ``dwellSeconds``, and clears the refusal it
    /// answers.
    private func ended(_ id: ClipboardTransferOperationID, _ end: ClipboardTransferEnd) {
        let since = live.first { $0.id == id }?.since
        remove(id)
        if let since { clearRefusal(answeredBy: end.final.gesture, startedAt: since) }
        ended.append(end)
        _ = clock.schedule(after: Self.dwellSeconds) { @MainActor [weak self] in
            self?.retireEnded(id)
        }
        recompute()
    }

    /// Records `refusal`, raised by the operation `id` names when one did, as
    /// the refusal that stands, absorbing a repeat of the same news.
    ///
    /// The N pasteboard fires of one refused multi-file paste each report the
    /// same refusal, and one message is what the user is owed. A gesture
    /// announced in between is a later one, so its repeat is announced again.
    private func refused(_ id: ClipboardTransferOperationID?, _ refusal: ClipboardTransferRefusal) {
        if let id { remove(id) }
        if let standing, standing.absorbsRepeats, standing.refusal.isSameNews(as: refusal) {
            recompute()
            return
        }
        standing = Standing(refusal: refusal)
        Self.logger.log(.notice, "\(refusal.logLine, privacy: .public)")
        recompute()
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

    /// Drops `refusal`, the refusal a surface rendered, when it is still the one
    /// that stands — the user dismissing it. One recorded since stays.
    public func dismiss(_ refusal: ClipboardTransferRefusal) {
        guard standing?.refusal == refusal else { return }
        standing = nil
        recompute()
    }

    // MARK: - Private

    private func remove(_ id: ClipboardTransferOperationID) {
        live.removeAll { $0.id == id }
    }

    /// Drops the ended operation `id` names, its dwell having passed.
    private func retireEnded(_ id: ClipboardTransferOperationID) {
        ended.removeAll { $0.operationID == id }
        recompute()
    }

    /// Drops the refusal that stands when a transfer of `gesture` begun at
    /// `startedAt`, ended without failing, answers it.
    private func clearRefusal(answeredBy gesture: ClipboardTransferGesture, startedAt: Date) {
        guard let standing, Self.answers(standing.refusal, gesture: gesture, startedAt: startedAt) else { return }
        self.standing = nil
    }

    /// Whether a transfer of `gesture` begun at `startedAt` that ended without
    /// failing — completed or cancelled — answers the refusal `standing`: only
    /// one of its own gesture recorded before it began, which it retried. It
    /// says nothing of another gesture's refusal, nor of one that failed while
    /// it ran.
    static func answers(
        _ standing: ClipboardTransferRefusal, gesture: ClipboardTransferGesture, startedAt: Date
    ) -> Bool {
        standing.gesture == gesture && standing.date < startedAt
    }

    /// Rebuilds ``report`` and notifies when it changed: ``onReportChanged``,
    /// then ``onRefusalChanged`` when the refusal is not the one before.
    private func recompute() {
        let next = ClipboardTransferReport(
            running: live.map(\.snapshot), ended: ended, refusal: standing?.refusal)
        guard next != report else { return }
        let refusalChanged = next.refusal != report.refusal
        report = next
        onReportChanged?(next)
        if refusalChanged { onRefusalChanged?(next.refusal) }
    }
}
