import Foundation
import KernovaSynchronization
import KernovaTestSupport
import Testing

@testable import KernovaTransferProgress

@Suite("ClipboardTransferReporter", .caseScoped)
@MainActor
struct ClipboardTransferReporterTests {
    /// A reporter whose dwell passes only when the test releases it from `clock`.
    private func makeReporter(clock: GatedEngineClock) -> ClipboardTransferReporter {
        ClipboardTransferReporter(clock: clock)
    }

    /// An operation whose Cancel sets `stopped`.
    private func makeOperation(
        _ reporter: ClipboardTransferReporter, stopped: Locked<Bool>
    ) -> ClipboardTransferOperation {
        ClipboardTransferOperation(
            gesture: .paste, direction: .inbound, peerName: "macOS TEST",
            // Nothing is driven through the operation itself here; a clock
            // nothing advances or releases keeps it from timing anything.
            revealDelay: 0, idleGap: 0, clock: GatedEngineClock(),
            onCancelRequested: { operation in
                stopped.withLock { $0 = true }
                return operation.endCancelledIfLive()
            },
            reporter: reporter)
    }

    private func snapshot(
        bytes: UInt64, total: UInt64 = 100, gesture: ClipboardTransferGesture = .paste
    ) -> ClipboardProgressSnapshot {
        ClipboardProgressSnapshot(
            direction: .inbound, peerName: "macOS TEST", currentItemName: nil, filesCompleted: 0,
            fileCount: 1, bytesTransferred: bytes, totalBytes: total, bytesPerSecond: nil,
            secondsRemaining: nil, gesture: gesture, elapsedSeconds: 1)
    }

    // MARK: - Surface entry points

    @Test("a cancel reaches the operation its readout named, not the newest one")
    func cancelReachesTheOperationItsReadoutNamed() {
        let clock = GatedEngineClock()
        let reporter = makeReporter(clock: clock)
        let olderStopped = Locked(false)
        let newerStopped = Locked(false)
        let older = makeOperation(reporter, stopped: olderStopped)
        let newer = makeOperation(reporter, stopped: newerStopped)

        reporter.publish(from: older, .running(snapshot(bytes: 1), since: Date()))
        reporter.publish(from: newer, .running(snapshot(bytes: 2), since: Date()))
        #expect(reporter.cancel(older.id))

        #expect(olderStopped.withLock { $0 })
        #expect(!newerStopped.withLock { $0 })
    }

    // MARK: - What answers a refusal

    /// A standing refusal, a completion after it, and whether the rule says the completion answers it.
    struct AnswerCase: Sendable, CustomTestStringConvertible {
        let refused: ClipboardTransferGesture
        /// Whether the refusal was recorded before the completing operation began.
        let refusedBeforeStart: Bool
        let completed: ClipboardTransferGesture
        let answers: Bool

        var testDescription: String {
            "\(refused) refused \(refusedBeforeStart ? "before" : "after") a \(completed) began: "
                + (answers ? "cleared" : "stays")
        }
    }

    @Test(
        "A completion clears a standing refusal only of its own gesture, recorded before it began",
        arguments: [
            AnswerCase(refused: .drop, refusedBeforeStart: true, completed: .paste, answers: false),
            AnswerCase(refused: .paste, refusedBeforeStart: true, completed: .paste, answers: true),
            AnswerCase(refused: .paste, refusedBeforeStart: false, completed: .paste, answers: false),
        ])
    func completionAnswersOnlyItsOwnGesture(_ answer: AnswerCase) async throws {
        let reporter = makeReporter(clock: GatedEngineClock())
        let refusal = ClipboardTransferFinish(
            gesture: answer.refused, outcome: .failed(.transferFailed), peerName: "macOS TEST",
            date: Date().addingTimeInterval(answer.refusedBeforeStart ? -1 : 1))
        if answer.refusedBeforeStart { reporter.finish(refusal) }
        // A clock nothing advances keeps the operation inside its reveal gate: it completes unseen, as a quick
        // paste does, or one a pasteboard reader other than the user's paste asked for.
        let operation = ClipboardTransferOperation(
            gesture: answer.completed, direction: .inbound, peerName: "macOS TEST", revealDelay: 1,
            clock: GatedEngineClock(), reporter: reporter)
        if !answer.refusedBeforeStart { reporter.finish(refusal) }

        operation.finish(.completed)
        try await drainMainQueue()

        #expect(reporter.refusal == (answer.answers ? nil : refusal))
    }

    // MARK: - The log

    @Test("the public log line of a drag out naming the entry the VM couldn't read holds none of its names")
    func unreadEntryStaysOutOfTheLog() throws {
        let names = ["Tax Returns", "Q3", "return.pdf"]
        var account = DragOutAccount(items: 3)
        account.landed = 2
        account.unreadable = .one(entry: ItemEntry(names))
        let finish = ClipboardTransferFinish(
            gesture: .dragOut, outcome: .failed(.dragOutShortfall(account)), peerName: "macOS TEST")

        let line = try #require(finish.logLine)
        for name in names { #expect(!line.contains(name), "\(line)") }
    }
}
