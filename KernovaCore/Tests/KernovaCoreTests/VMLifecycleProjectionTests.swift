import Foundation
import KernovaCommandModel
import KernovaTestSupport
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// The facts and the display projection every surface reads off a lifecycle,
/// over every fixture lifecycle.
///
/// Admission's own reading of a lifecycle is ``VMAdmissionTests``'.
@Suite("VMLifecycle Projection Tests", .caseScoped)
@MainActor
struct VMLifecycleProjectionTests {
    private static let session = VMLifecycleFixtures.session

    // MARK: - Projections

    private struct Row {
        let sessionID: UUID?
        let holdsLiveIdentity: Bool
        let hasActiveDisplay: Bool
        let isAtRest: Bool
    }

    /// One row per ``VMLifecycleFixtures/all`` entry, in its order,
    /// written out independently of the projections.
    private static let expected: [Row] = {
        let s = session
        return [
            // Settled.
            Row(
                sessionID: nil, holdsLiveIdentity: false,
                hasActiveDisplay: false, isAtRest: true),
            Row(
                sessionID: nil, holdsLiveIdentity: false,
                hasActiveDisplay: false, isAtRest: true),
            Row(
                sessionID: nil, holdsLiveIdentity: false,
                hasActiveDisplay: false, isAtRest: true),
            Row(
                sessionID: nil, holdsLiveIdentity: false,
                hasActiveDisplay: true, isAtRest: true),
            Row(
                sessionID: s, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            Row(
                sessionID: s, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            Row(
                sessionID: nil, holdsLiveIdentity: false,
                hasActiveDisplay: false, isAtRest: false),
            // Starting, before and after it bound its session.
            Row(
                sessionID: nil, holdsLiveIdentity: true,
                hasActiveDisplay: false, isAtRest: false),
            Row(
                sessionID: s, holdsLiveIdentity: true,
                hasActiveDisplay: false, isAtRest: false),
            // Restoring a saved state.
            Row(
                sessionID: nil, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            // Setting up.
            Row(
                sessionID: nil, holdsLiveIdentity: true,
                hasActiveDisplay: false, isAtRest: false),
            // Reverting a live VM.
            Row(
                sessionID: s, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            // Pausing and resuming show the VM as it stands.
            Row(
                sessionID: s, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            Row(
                sessionID: s, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            // Saving.
            Row(
                sessionID: s, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            // Capturing live, and cold.
            Row(
                sessionID: s, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            Row(
                sessionID: nil, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            // Snapshot delete, USB attach, media reconcile.
            Row(
                sessionID: s, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            Row(
                sessionID: s, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            Row(
                sessionID: s, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            // A Force Stop waits on a session, whose display is shown until it ends.
            Row(
                sessionID: s, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            // Deleting a stopped VM, and creating a disk on one.
            Row(
                sessionID: nil, holdsLiveIdentity: false,
                hasActiveDisplay: false, isAtRest: false),
            Row(
                sessionID: nil, holdsLiveIdentity: false,
                hasActiveDisplay: false, isAtRest: false),
            // Creating a removable disk on a running VM.
            Row(
                sessionID: s, holdsLiveIdentity: true,
                hasActiveDisplay: true, isAtRest: false),
            // Deleting a snapshot of a stopped VM.
            Row(
                sessionID: nil, holdsLiveIdentity: false,
                hasActiveDisplay: false, isAtRest: false),
        ]
    }()

    @Test("Every lifecycle projects what the table states")
    func projections() {
        let lifecycles = VMLifecycleFixtures.all
        #expect(lifecycles.count == Self.expected.count)
        for (lifecycle, row) in zip(lifecycles, Self.expected) {
            #expect(lifecycle.sessionID == row.sessionID, "sessionID of \(lifecycle)")
            #expect(lifecycle.holdsLiveIdentity == row.holdsLiveIdentity, "holdsLiveIdentity of \(lifecycle)")
            #expect(lifecycle.hasActiveDisplay == row.hasActiveDisplay, "hasActiveDisplay of \(lifecycle)")
            #expect(lifecycle.isAtRest == row.isAtRest, "isAtRest of \(lifecycle)")
        }
    }
}
