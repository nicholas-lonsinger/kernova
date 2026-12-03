import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// The one report every surface reads of a VM, built from its stored
/// lifecycle, and the one rule every surface shows it by — over every fixture
/// lifecycle, each kind of owed work, and each network report.
@Suite("VM state report", .caseScoped)
@MainActor
struct VMStateReportTests {
    private static let session = VMLifecycleFixtures.session

    /// What the report states of one lifecycle, written out independently of
    /// the builder.
    private struct Row {
        let status: VMStatus
        let operation: VMHoldingOperation?
        let guest: VMGuestState?
        var pendingStop: VMPendingStop? = nil
        var shutdownRequestInFlight = false
        var failureMessage: String? = nil
    }

    /// One row per ``VMLifecycleFixtures/all`` entry, in its order.
    private static let fixtureRows: [Row] = [
        // Settled.
        Row(status: .stopped, operation: nil, guest: nil),
        Row(status: .initialBoot, operation: nil, guest: nil),
        Row(status: .failed, operation: nil, guest: nil, failureMessage: "Boot failed."),
        Row(status: .suspended, operation: nil, guest: nil),
        Row(status: .running, operation: nil, guest: .executing),
        Row(status: .paused, operation: nil, guest: .paused),
        Row(status: .stopped, operation: nil, guest: nil),
        // Starting, before and after it bound its session: nothing has run.
        Row(status: .stopped, operation: .starting, guest: nil),
        Row(status: .stopped, operation: .starting, guest: .notStarted),
        // Restoring a saved state: its memory is still on disk.
        Row(status: .suspended, operation: .restoringSavedState, guest: nil),
        Row(status: .initialBoot, operation: .installingMacOS, guest: nil),
        Row(status: .running, operation: .revertingToSnapshot, guest: .executing),
        Row(status: .running, operation: .pausing, guest: .executing),
        Row(status: .paused, operation: .resuming, guest: .paused),
        Row(status: .running, operation: .suspending, guest: .executing),
        Row(status: .running, operation: .takingSnapshot, guest: .executing),
        Row(status: .stopped, operation: .takingSnapshot, guest: nil),
        Row(status: .running, operation: .deletingSnapshot, guest: .executing),
        Row(status: .running, operation: .attachingUSBAccessory, guest: .executing),
        Row(status: .running, operation: .updatingRemovableMedia, guest: .executing),
        Row(status: .running, operation: .forceStopping, guest: .executing, pendingStop: .forceStop),
        Row(status: .stopped, operation: .deleting, guest: nil),
        Row(status: .stopped, operation: .creatingStorageDisk, guest: nil),
        Row(status: .running, operation: .creatingRemovableDisk, guest: .executing),
        Row(status: .stopped, operation: .deletingSnapshot, guest: nil),
    ]

    /// Lifecycles the fixtures hold none of, each with its row.
    private static func extraLifecycles() -> [(VMLifecycle, Row)] {
        let s = session
        let live = VMLifecycle.running(sessionID: s)

        // A Force Stop landing under an operation that tolerates one: the
        // Force Stop names what holds the VM.
        let deleteForceStopped = VMLifecycle.operating(.deletingSnapshot, from: live).forceStopPending()

        // A return to the Ephemeral baseline.
        var baselineRevert = VMLifecycle.stopped
        baselineRevert.begin(
            .bringUp(.reverting(snapshotID: UUID(), resumesAfter: false)), outcome: VMOutcome(),
            restoresEphemeralBaseline: true)

        // A start whose session Virtualization stopped with an error.
        let crashedStart = VMLifecycle.operating(
            .bringUp(.guestStart(.starting(recovery: false))), from: .stopped, boundSession: s,
            sessionEnd: .stoppedWithError(message: "Crashed."))

        // A shutdown request being sent to a running guest.
        var requested = live
        requested.markStopRequest(true, on: s)

        // A revert tearing its live session down itself.
        var revertTeardown = VMLifecycle.operating(
            .bringUp(.reverting(snapshotID: UUID(), resumesAfter: true)), from: live)
        revertTeardown.setOperationStop(.byOperation(VMOutcome()))

        return [
            (
                deleteForceStopped,
                Row(status: .running, operation: .forceStopping, guest: .executing, pendingStop: .forceStop)
            ),
            (baselineRevert, Row(status: .stopped, operation: .revertingToBaseline, guest: nil)),
            (crashedStart, Row(status: .failed, operation: .starting, guest: nil, failureMessage: "Crashed.")),
            (requested, Row(status: .running, operation: nil, guest: .executing, shutdownRequestInFlight: true)),
            (
                revertTeardown,
                Row(status: .running, operation: .revertingToSnapshot, guest: .executing, pendingStop: .byOperation)
            ),
        ]
    }

    /// Each kind of work a VM can be owed, and the name the report gives it.
    private static let owedWork: [(VMFollowUp.Work, VMOwedWork)] = [
        (.start, .start),
        (.restartBoot, .restart),
        (.ephemeralBaselineRevert, .baselineRevert),
        (.sleepPause, .pauseForSleep),
        (.wakeResume, .resumeAfterWake),
        (.mediaReconcile, .removableMediaUpdate),
        (.accessoryAttach(registryID: 7), .usbAccessoryAttach),
        (.afterRestoration(.start(recovery: false)), .start),
        (.afterRestoration(.resume), .resume),
        (.afterRestoration(.operation(.copyingOut(.stopped))), .request),
    ]

    /// The coarse state each status is in — the one rule relating them.
    private static let groups: [VMStatus: VMStateBucket] = [
        .stopped: .stopped, .initialBoot: .stopped, .failed: .stopped, .suspended: .suspended,
        .running: .running, .paused: .running, .heldByAnotherCopy: .heldByAnotherCopy, .preparing: .preparing,
    ]

    /// The color each status is shown in while nothing stands beside it.
    private static let ownTints: [VMStatus: VMStatusTint] = [
        .stopped: .stopped, .initialBoot: .warning, .failed: .error, .suspended: .warning,
        .running: .running, .paused: .pausedInMemory, .heldByAnotherCopy: .heldByAnotherCopy,
        .preparing: .warning,
    ]

    private static func followUp(_ work: VMFollowUp.Work) -> VMFollowUp {
        let scope: VMFollowUp.Scope = work == .restartBoot ? .afterSession(session) : .vm
        let rank: VMFollowUp.Rank = work == .ephemeralBaselineRevert ? .restoration : .ordinary
        return VMFollowUp(scope: scope, rank: rank, work: work) { _ in }
    }

    @Test("Every lifecycle, owed work and network report reads as the table states, and shows by the one rule")
    func everyStateReportsAndShowsByTheRule() throws {
        let fixtures = VMLifecycleFixtures.all
        try #require(fixtures.count == Self.fixtureRows.count)
        let lifecycles = Array(zip(fixtures, Self.fixtureRows)) + Self.extraLifecycles()
        // None, each kind alone, and two at once in arrival order.
        let owedCases: [[(VMFollowUp.Work, VMOwedWork)]] =
            [[]] + Self.owedWork.map { [$0] } + [[Self.owedWork[1], Self.owedWork[0]]]
        let networks: [VMNetworkAttachment?] = [nil] + VMNetworkAttachment.allCases

        for (lifecycle, row) in lifecycles {
            for owed in owedCases {
                for network in networks {
                    var owing = lifecycle
                    owing.owed = owed.map { Self.followUp($0.0) }
                    let report = VMStateReport(
                        lifecycle: owing, heldByAnotherCopy: false, network: network, agentStatus: nil,
                        address: .notSeen)
                    let label = "\(lifecycle.standing) \(row.operation.map(\.rawValue) ?? "-") owing \(owed.map(\.1))"

                    // What the report states.
                    #expect(report.status == row.status, "\(label)")
                    #expect(report.failureMessage == row.failureMessage, "\(label)")
                    #expect(report.operation == row.operation, "\(label)")
                    #expect(report.owed == owed.map(\.1), "\(label)")
                    #expect(report.session?.guest == row.guest, "\(label)")
                    #expect(report.session?.id == (row.guest == nil ? nil : Self.session), "\(label)")
                    #expect(report.session?.pendingStop == row.pendingStop, "\(label)")
                    #expect(
                        (report.session?.shutdownRequestInFlight ?? false) == row.shutdownRequestInFlight, "\(label)")
                    #expect(report.network == network, "\(label)")

                    // The one rule relating the status and the coarse state.
                    #expect(report.status.group == Self.groups[report.status], "\(label)")

                    // The one rule every surface shows it by: the status,
                    // then what Kernova is doing, then what it owes.
                    let shown = report.presentation()
                    let besides = [report.operation?.displayName].compactMap(\.self) + report.owed.map(\.displayName)
                    #expect(shown.parts == [report.status.displayName] + besides, "\(label)")
                    #expect(shown.status == report.status, "\(label)")
                    #expect(shown.isBusy == (report.operation != nil), "\(label)")
                    #expect(shown.activity == report.operation?.displayName, "\(label)")
                    let offNetwork = network != nil && network != .attached
                    let expectedTint = besides.isEmpty && !offNetwork ? Self.ownTints[report.status] : .warning
                    #expect(shown.tint == expectedTint, "\(label)")
                    // The tooltip leads with the line every other surface
                    // shows, and explains an owed restart exactly when one is.
                    #expect(shown.toolTip.hasPrefix(shown.text), "\(label)")
                    let restartNote = "Kernova starts it again once its guest shuts down."
                    #expect(shown.notes.contains(restartNote) == report.owed.contains(.restart), "\(label)")
                }
            }
        }
    }

    @Test("A VM another copy of Kernova holds reports that hold as what it is, whatever this copy last read")
    func heldByAnotherCopyIsTheStatus() {
        for lifecycle in VMLifecycleFixtures.settled where lifecycle.isAtRest {
            let report = VMStateReport(
                lifecycle: lifecycle, heldByAnotherCopy: true, network: nil, agentStatus: nil, address: .notRunning)
            #expect(report.status == .heldByAnotherCopy, "\(lifecycle.standing)")
            #expect(report.failureMessage == nil, "\(lifecycle.standing)")
            #expect(report.status.group == .heldByAnotherCopy, "\(lifecycle.standing)")
            #expect(report.presentation().tint == .heldByAnotherCopy, "\(lifecycle.standing)")
        }
    }

    @Test("A live network device reads as on its fallback only for a Bridged VM on its own NAT network")
    func networkAttachmentReadsTheChoice() throws {
        let fallback = try #require(NetworkAttachmentPlan.bridgedFallback.vmnetSelection)
        let ownNAT = VMJoinedNetwork.vmnet(fallback.network(of: UUID()))
        let cases: [(NetworkAttachmentState, VMJoinedNetwork?, VMNetworkAttachment)] = [
            (.attached(.bridgedFallback), .bridged, .bridgedFallback),
            // The same network, chosen: a NAT VM on a network of its own.
            (.attached(.bridgedFallback), ownNAT, .attached),
            (.attached(.bridged("en0")), .bridged, .attached),
            (.attached(.nat), nil, .attached),
            (.detached(retrying: false), .bridged, .detached),
            (.detached(retrying: true), ownNAT, .detachedRetrying),
        ]
        for (state, joined, expected) in cases {
            #expect(
                VMNetworkAttachment(state, joined: joined) == expected, "\(state) joining \(String(describing: joined))"
            )
        }
    }
}
