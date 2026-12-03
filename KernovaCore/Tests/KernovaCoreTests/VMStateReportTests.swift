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

    /// What the report states of one lifecycle, and how it shows with
    /// nothing owed on the chosen network, written out independently of the
    /// builder and the presentation.
    private struct Row {
        let status: VMStatus
        let operation: VMHoldingOperation?
        let guest: VMGuestState?
        /// A session is in memory whose guest no call has reported.
        var unreported = false
        var pendingStop: VMPendingStop? = nil
        var shutdownRequestInFlight = false
        var failure: VMFailureReport? = nil
        /// The status line's first part.
        let line: String
        /// The part naming the failure.
        var failed: String? = nil
        let tint: VMStatusTint
        /// The sentence the line's first part carries, if any.
        var note: String? = nil
    }

    private static func failure(_ kind: VMFailureKind, _ message: String) -> VMFailureReport {
        VMFailureReport(kind: kind, message: message)
    }

    private static let initialBootNote = "Start sets up its guest first."
    private static let suspendedNote = "Its state is saved to disk."
    private static let pausedNote = "Its guest is paused in memory."
    private static let restartNote = "Kernova starts it again once its guest shuts down."

    /// One row per ``VMLifecycleFixtures/all`` entry, in its order.
    private static let fixtureRows: [Row] = [
        // Settled.
        Row(status: .stopped, operation: nil, guest: nil, line: "Stopped", tint: .stopped),
        Row(
            status: .initialBoot, operation: nil, guest: nil, line: "Initial Boot", tint: .warning,
            note: initialBootNote),
        // A start that failed, beside where it left the VM.
        Row(
            status: .stopped, operation: nil, guest: nil, failure: failure(.start, "Boot failed."), line: "Stopped",
            failed: "Start Failed", tint: .error),
        Row(status: .suspended, operation: nil, guest: nil, line: "Suspended", tint: .warning, note: suspendedNote),
        Row(status: .running, operation: nil, guest: .executing, line: "Running", tint: .running),
        Row(status: .paused, operation: nil, guest: .paused, line: "Paused", tint: .pausedInMemory, note: pausedNote),
        Row(status: .stopped, operation: nil, guest: nil, line: "Stopped", tint: .stopped),
        // Starting, before and after it bound its session: nothing has run.
        Row(status: .stopped, operation: .starting, guest: nil, line: "Starting", tint: .warning),
        Row(status: .stopped, operation: .starting, guest: nil, unreported: true, line: "Starting", tint: .warning),
        // Restoring a saved state: its memory is still on disk.
        Row(status: .suspended, operation: .restoringSavedState, guest: nil, line: "Restoring", tint: .warning),
        Row(status: .initialBoot, operation: .installingMacOS, guest: nil, line: "Installing macOS", tint: .warning),
        Row(
            status: .running, operation: .revertingToSnapshot, guest: .executing, line: "Reverting to Snapshot",
            tint: .warning),
        Row(status: .running, operation: .pausing, guest: .executing, line: "Pausing", tint: .warning),
        Row(status: .paused, operation: .resuming, guest: .paused, line: "Resuming", tint: .warning),
        Row(status: .running, operation: .suspending, guest: .executing, line: "Suspending", tint: .warning),
        Row(status: .running, operation: .takingSnapshot, guest: .executing, line: "Taking Snapshot", tint: .warning),
        Row(status: .stopped, operation: .takingSnapshot, guest: nil, line: "Taking Snapshot", tint: .warning),
        Row(
            status: .running, operation: .deletingSnapshot, guest: .executing, line: "Deleting Snapshot", tint: .warning
        ),
        Row(
            status: .running, operation: .attachingUSBAccessory, guest: .executing, line: "Attaching USB Accessory",
            tint: .warning),
        Row(
            status: .running, operation: .updatingRemovableMedia, guest: .executing,
            line: "Updating Removable Media", tint: .warning),
        Row(
            status: .running, operation: .forceStopping, guest: .executing, pendingStop: .forceStop,
            line: "Force Stopping", tint: .warning),
        Row(status: .stopped, operation: .deleting, guest: nil, line: "Deleting", tint: .warning),
        Row(
            status: .stopped, operation: .creatingStorageDisk, guest: nil, line: "Creating Storage Disk", tint: .warning
        ),
        Row(
            status: .running, operation: .creatingRemovableDisk, guest: .executing, line: "Creating Removable Disk",
            tint: .warning),
        Row(status: .stopped, operation: .deletingSnapshot, guest: nil, line: "Deleting Snapshot", tint: .warning),
    ]

    /// `kind` admitted from `admittedFrom`, its session's guest placed at
    /// `guest` — where the status and what the operation was admitted from
    /// part ways.
    private static func holding(
        _ kind: VMOperationKind, from admittedFrom: VMLifecycle, guest: VMLifecycle.Session.Guest
    ) -> VMLifecycle {
        var lifecycle = VMLifecycle.operating(kind, from: admittedFrom)
        guard case .operating(let operation, _) = lifecycle.state else { return lifecycle }
        lifecycle.state = .operating(
            operation, on: .live(VMLifecycle.Session(placedForTesting: session, guest: guest), stop: nil))
        return lifecycle
    }

    /// Lifecycles the fixtures hold none of, each with its row.
    private static func extraLifecycles() -> [(VMLifecycle, Row)] {
        let s = session
        let live = VMLifecycle.running(sessionID: s)

        // A Force Stop landing under an operation that tolerates one: the
        // Force Stop names what holds the VM.
        let deleteForceStopped = VMLifecycle.operating(.deletingSnapshot, from: live).forceStopPending()

        // A return to the Ephemeral baseline, settling a session
        // Virtualization stopped with an error: no new work, so the failure
        // stands.
        var baselineRevert = VMLifecycle.stopped.holdingFailure(.stoppedWithError, "Crashed.")
        baselineRevert.begin(
            .bringUp(.reverting(snapshotID: UUID(), resumesAfter: false)), origin: .sessionEndRevert,
            outcome: VMOutcome(), restoresEphemeralBaseline: true)

        // A start whose session Virtualization stopped with an error, which
        // records it.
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

        // The macOS installer's session, whose guest no call reports, and
        // the installer's own stop of it.
        let install = VMOperationKind.bringUp(.settingUp(.macOSInstall))
        let installing = VMLifecycle.operating(install, from: .initialBoot, boundSession: s)
        var installerStopping = installing
        installerStopping.setOperationStop(.byOperation(VMOutcome()))

        let start = VMOperationKind.bringUp(.guestStart(.starting(recovery: false)))
        let revert = VMOperationKind.bringUp(.reverting(snapshotID: UUID(), resumesAfter: false))
        let paused = VMLifecycle.livePaused(sessionID: s)
        return [
            (
                deleteForceStopped,
                Row(
                    status: .running, operation: .forceStopping, guest: .executing, pendingStop: .forceStop,
                    line: "Force Stopping", tint: .warning)
            ),
            (
                baselineRevert,
                Row(
                    status: .stopped, operation: .revertingToBaseline, guest: nil,
                    failure: failure(.stoppedWithError, "Crashed."), line: "Reverting to Baseline",
                    failed: "Stopped With an Error", tint: .warning)
            ),
            (
                crashedStart,
                Row(
                    status: .stopped, operation: .starting, guest: nil, failure: failure(.stoppedWithError, "Crashed."),
                    line: "Starting", failed: "Stopped With an Error", tint: .warning)
            ),
            (
                requested,
                Row(
                    status: .running, operation: nil, guest: .executing, shutdownRequestInFlight: true, line: "Running",
                    tint: .running)
            ),
            (
                revertTeardown,
                Row(
                    status: .running, operation: .revertingToSnapshot, guest: .executing, pendingStop: .byOperation,
                    line: "Reverting to Snapshot", tint: .warning)
            ),
            // A guest paused under the operation writing its state.
            (
                holding(.saving, from: live, guest: .paused),
                Row(status: .paused, operation: .suspending, guest: .paused, line: "Suspending", tint: .warning)
            ),
            (
                holding(.capturingSnapshot(.live), from: live, guest: .paused),
                Row(
                    status: .paused, operation: .takingSnapshot, guest: .paused, line: "Taking Snapshot", tint: .warning
                )
            ),
            (
                holding(.copyingOut(.live), from: live, guest: .paused),
                Row(status: .paused, operation: .cloning, guest: .paused, line: "Cloning", tint: .warning)
            ),
            // A bring-up whose guest has executed.
            (
                holding(start, from: .stopped, guest: .executing),
                Row(status: .running, operation: .starting, guest: .executing, line: "Starting", tint: .warning)
            ),
            (
                installing,
                Row(
                    status: .initialBoot, operation: .installingMacOS, guest: nil, unreported: true,
                    line: "Installing macOS", tint: .warning)
            ),
            (
                installerStopping,
                Row(
                    status: .initialBoot, operation: .installingMacOS, guest: nil, unreported: true,
                    pendingStop: .byOperation, line: "Installing macOS", tint: .warning)
            ),
            // A session ended under an operation that is no bring-up.
            (
                .operating(.capturingSnapshot(.live), from: live, sessionEnd: .poweredOff),
                Row(status: .stopped, operation: .takingSnapshot, guest: nil, line: "Taking Snapshot", tint: .warning)
            ),
            (
                .operating(
                    .attachingUSB(registryID: 1), from: live, sessionEnd: .stoppedWithError(message: "Crashed.")),
                Row(
                    status: .stopped, operation: .attachingUSBAccessory, guest: nil,
                    failure: failure(.stoppedWithError, "Crashed."), line: "Attaching USB Accessory",
                    failed: "Stopped With an Error", tint: .warning)
            ),
            // Each failure beside the rest or session it left, and one an
            // operation that does not supersede it holds.
            (
                .suspended.holdingFailure(.resume, "Restore failed."),
                Row(
                    status: .suspended, operation: nil, guest: nil, failure: failure(.resume, "Restore failed."),
                    line: "Suspended", failed: "Resume Failed", tint: .error, note: suspendedNote)
            ),
            (
                .initialBoot.holdingFailure(.start, "Install failed."),
                Row(
                    status: .initialBoot, operation: nil, guest: nil, failure: failure(.start, "Install failed."),
                    line: "Initial Boot", failed: "Start Failed", tint: .error, note: initialBootNote)
            ),
            (
                .stopped.holdingFailure(.suspend, "Save failed."),
                Row(
                    status: .stopped, operation: nil, guest: nil, failure: failure(.suspend, "Save failed."),
                    line: "Stopped", failed: "Suspend Failed", tint: .error)
            ),
            (
                .stopped.holdingFailure(.stoppedWithError, "Crashed."),
                Row(
                    status: .stopped, operation: nil, guest: nil, failure: failure(.stoppedWithError, "Crashed."),
                    line: "Stopped", failed: "Stopped With an Error", tint: .error)
            ),
            (
                paused.holdingFailure(.resume, "Resume failed."),
                Row(
                    status: .paused, operation: nil, guest: .paused, failure: failure(.resume, "Resume failed."),
                    line: "Paused", failed: "Resume Failed", tint: .error, note: pausedNote)
            ),
            (
                live.holdingFailure(.start, "Setup after boot failed."),
                Row(
                    status: .running, operation: nil, guest: .executing,
                    failure: failure(.start, "Setup after boot failed."), line: "Running", failed: "Start Failed",
                    tint: .error)
            ),
            (
                .operating(.capturingSnapshot(.stopped), from: .stopped.holdingFailure(.start, "Boot failed.")),
                Row(
                    status: .stopped, operation: .takingSnapshot, guest: nil, failure: failure(.start, "Boot failed."),
                    line: "Taking Snapshot", failed: "Start Failed", tint: .warning)
            ),
            (
                .operating(.discardingSavedState, from: .suspended.holdingFailure(.resume, "Restore failed.")),
                Row(
                    status: .suspended, operation: .discardingSavedState, guest: nil,
                    failure: failure(.resume, "Restore failed."), line: "Discarding Saved State",
                    failed: "Resume Failed", tint: .warning)
            ),
            // The next start, resume, suspend or revert supersedes it.
            (
                .operating(start, from: .stopped.holdingFailure(.start, "Boot failed.")),
                Row(status: .stopped, operation: .starting, guest: nil, line: "Starting", tint: .warning)
            ),
            (
                .operating(revert, from: .stopped.holdingFailure(.stoppedWithError, "Crashed.")),
                Row(
                    status: .stopped, operation: .revertingToSnapshot, guest: nil, line: "Reverting to Snapshot",
                    tint: .warning)
            ),
            (
                .operating(.resuming, from: paused.holdingFailure(.resume, "Resume failed.")),
                Row(status: .paused, operation: .resuming, guest: .paused, line: "Resuming", tint: .warning)
            ),
            (
                .operating(.saving, from: live.holdingFailure(.start, "Setup after boot failed.")),
                Row(status: .running, operation: .suspending, guest: .executing, line: "Suspending", tint: .warning)
            ),
        ]
    }

    /// Each kind of work a VM can be owed: the request the report names it
    /// by, and what the line reads for it — none for work Kernova owes on its
    /// own account.
    private static let owedWork: [(VMFollowUp.Work, (VMOwedWork, String)?)] = [
        (.start, (.start, "Start Requested")),
        (.restartBoot, (.restart, "Restart Requested")),
        (.ephemeralBaselineRevert, nil),
        (.sleepPause, nil),
        (.wakeResume, nil),
        (.mediaReconcile, nil),
        (.accessoryAttach(registryID: 7), nil),
        (.afterRestoration(.start(recovery: false)), (.start, "Start Requested")),
        (.afterRestoration(.resume), (.resume, "Resume Requested")),
        (.afterRestoration(.takeSnapshot), (.takeSnapshot, "Snapshot Requested")),
        (.afterRestoration(.clone), (.clone, "Clone Requested")),
    ]

    /// The coarse state each status is in — the one rule relating them.
    private static let groups: [VMStatus: VMStateBucket] = [
        .stopped: .stopped, .initialBoot: .stopped, .suspended: .suspended,
        .running: .running, .paused: .running, .heldByAnotherCopy: .heldByAnotherCopy, .preparing: .preparing,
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
        // Owed, and what the report and the line make of it: none, each kind
        // alone, two at once in arrival order, and one request owed twice.
        let owedCases: [(work: [VMFollowUp.Work], named: [(VMOwedWork, String)])] =
            [([], [])] + Self.owedWork.map { ([$0.0], [$0.1].compactMap(\.self)) } + [
                ([.restartBoot, .start], [(.restart, "Restart Requested"), (.start, "Start Requested")]),
                ([.start, .afterRestoration(.start(recovery: false))], [(.start, "Start Requested")]),
            ]
        let networks: [VMNetworkAttachment?] = [nil] + VMNetworkAttachment.allCases

        for (lifecycle, row) in lifecycles {
            for owed in owedCases {
                for network in networks {
                    var owing = lifecycle
                    owing.owed = owed.work.map(Self.followUp)
                    let report = VMStateReport(
                        lifecycle: owing, heldByAnotherCopy: false, network: network, agentStatus: nil,
                        address: .notSeen)
                    let label = "\(row.line) \(lifecycle.standing) owing \(owed.work) on \(String(describing: network))"

                    // What the report states.
                    #expect(report.status == row.status, "\(label)")
                    #expect(report.failure == row.failure, "\(label)")
                    #expect(report.operation == row.operation, "\(label)")
                    #expect(report.owed == owed.named.map(\.0), "\(label)")
                    #expect(report.session?.guest == row.guest, "\(label)")
                    #expect(
                        report.session?.id == (row.guest == nil && !row.unreported ? nil : Self.session), "\(label)")
                    #expect(report.session?.pendingStop == row.pendingStop, "\(label)")
                    #expect(
                        (report.session?.shutdownRequestInFlight ?? false) == row.shutdownRequestInFlight, "\(label)")
                    #expect(report.network == network, "\(label)")

                    // The one rule relating the status and the coarse state.
                    #expect(report.status.group == Self.groups[report.status], "\(label)")

                    // How it shows.
                    let shown = report.presentation()
                    #expect(
                        shown.parts == [row.line] + [row.failed].compactMap(\.self) + owed.named.map(\.1), "\(label)")
                    #expect(shown.status == row.status, "\(label)")
                    #expect(shown.isBusy == (row.operation != nil), "\(label)")
                    #expect(shown.activity == (row.operation == nil ? nil : row.line), "\(label)")
                    let asChosen = owed.named.isEmpty && (network == nil || network == .attached)
                    #expect(shown.tint == (asChosen ? row.tint : .warning), "\(label)")
                    let restart = owed.named.contains { $0.0 == .restart } ? [Self.restartNote] : []
                    #expect(shown.notes == [row.note, row.failure?.message].compactMap(\.self) + restart, "\(label)")
                    #expect(shown.toolTip.hasPrefix(shown.text), "\(label)")
                }
            }
        }
    }

    @Test("A VM another copy of Kernova holds reports that hold as what it is, whatever this copy last read")
    func heldByAnotherCopyIsTheStatus() {
        for lifecycle in VMLifecycleFixtures.settled where lifecycle.isAtRest && lifecycle.failure == nil {
            let report = VMStateReport(
                lifecycle: lifecycle, heldByAnotherCopy: true, network: nil, agentStatus: nil,
                address: .heldByAnotherCopy)
            #expect(report.status == .heldByAnotherCopy, "\(lifecycle.standing)")
            #expect(report.failure == nil, "\(lifecycle.standing)")
            #expect(report.status.group == .heldByAnotherCopy, "\(lifecycle.standing)")
            #expect(report.presentation().tint == .heldByAnotherCopy, "\(lifecycle.standing)")
        }
        // What this copy's last start left stands beside the hold.
        let failed = VMStateReport(
            lifecycle: .stopped.holdingFailure(.start, "Boot failed."), heldByAnotherCopy: true, network: nil,
            agentStatus: nil, address: .heldByAnotherCopy)
        #expect(failed.status == .heldByAnotherCopy)
        #expect(failed.failure == VMFailureReport(kind: .start, message: "Boot failed."))
        #expect(failed.presentation().parts == ["In use by another copy of Kernova", "Start Failed"])
        #expect(failed.presentation().tint == .error)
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
