import Foundation
import KernovaAgentHost
import KernovaCommandModel

@testable import KernovaCore

/// Stands in for a `VMSession` and the machine behind it, modelling VZ's own
/// `state` rather than the caller's intent.
///
/// `pauseIfRunning` and `resumeIfPaused` act on whatever the guest is doing,
/// as VZ's do. One a ``FakeVMEngine`` made, or placed on a VM, answers by that
/// engine's script and delivers its events as a `VMSession` does.
actor FakeVMSession: VMSessionOperating {
    enum GuestState: Sendable {
        /// A machine just made, which nothing has started or restored.
        case notStarted
        /// Loaded from a saved state and not yet resumed.
        case restored
        case running
        case paused
    }

    nonisolated let id: UUID
    nonisolated let hasUSBController = false

    /// The engine whose script this session answers by, `nil` for one a test
    /// drives directly.
    private nonisolated let engine: FakeVMEngine?
    /// Where the session delivers its events.
    private nonisolated let events: VMSessionEvents?

    /// What the guest is doing, mutated by the calls made on the session.
    private(set) var guestState: GuestState
    private(set) var calls: [String] = []

    /// Whether a save lays a stand-in file at the URL it was handed, as VZ
    /// lays the saved state — for a caller that reads the file's presence.
    private let writesStateFile: Bool

    /// Runs once the state has been written, before the disks are copied — the
    /// seam a test lands a mid-capture guest failure through, so the capture
    /// finds its session gone at exactly the point a real one would.
    private var afterSave: (@Sendable () async -> Void)?

    init(
        id: UUID = UUID(), guestState: GuestState, writesStateFile: Bool = false,
        engine: FakeVMEngine? = nil, events: VMSessionEvents? = nil
    ) {
        self.id = id
        self.guestState = guestState
        self.writesStateFile = writesStateFile
        self.engine = engine
        self.events = events
    }

    // MARK: - Start and Stop

    func start(_ boot: VMGuestBoot, _ execution: borrowing VMGuestExecution) async throws {
        calls.append("start")
        try await engine?.guestStarting(boot.recovery ? .recoveryBoot : .coldBoot)
        guestState = .running
    }

    /// Sent from the main actor, as the service that sends it is.
    nonisolated func stop() {
        MainActor.assumeIsolated { engine?.stopSent(to: id, events) }
    }

    func requestStop() async throws {
        calls.append("requestStop")
        try await engine?.stopRequested(of: id, events)
    }

    // MARK: - Devices

    func attachMassStorage(url: URL, readOnly: Bool, uuid: UUID?) async throws -> UUID {
        calls.append("attachMassStorage")
        return uuid ?? UUID()
    }

    nonisolated func makeAgentTransport() -> (any GuestStreamTransport)? { nil }

    nonisolated func applyDirectoryShare(_ share: MacOSDirectoryShare, installed: @escaping @Sendable () -> Void) {
        installed()
    }

    // MARK: - Pause, Save and Restore

    func setAfterSave(_ work: @escaping @Sendable () async -> Void) {
        afterSave = work
    }

    func pause(_ grant: borrowing VMGuestPause) async throws {
        calls.append("pause")
        try await engine?.guestPausing()
        guestState = .paused
    }

    /// What a pause throws, standing in for a guest VZ will not pause.
    private var pauseError: (any Error)?

    func setPauseError(_ error: any Error) {
        pauseError = error
    }

    func pauseIfRunning(_ grant: borrowing VMGuestPause) async throws -> Bool {
        calls.append("pauseIfRunning")
        guard guestState == .running else { return false }
        if let pauseError { throw pauseError }
        guestState = .paused
        return true
    }

    func resumeIfPaused(_ execution: borrowing VMGuestExecution) async throws -> Bool {
        calls.append("resumeIfPaused")
        guard guestState == .paused else { return false }
        guestState = .running
        return true
    }

    private var detachError: (any Error)?

    /// Fails the detach of every device.
    func setDetachError(_ error: any Error) {
        detachError = error
    }

    func detachUSBDevice(uuid: UUID) async throws {
        calls.append("detachUSBDevice")
        if let detachError { throw detachError }
    }

    /// What a save throws once it has written its file, standing in for a
    /// state VZ fails to finish.
    private var saveError: (any Error)?

    func setSaveError(_ error: (any Error)?) {
        saveError = error
    }

    func saveMachineState(to url: URL, _ grant: VMLiveStateCapture.SaveGrant) async throws {
        calls.append("saveMachineState")
        if writesStateFile {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("saved-state".utf8).write(to: url)
        }
        await engine?.stateSaved()
        await afterSave?()
        if let saveError { throw saveError }
        if let error = await engine?.saveError { throw error }
    }

    /// The URLs `restoreMachineState(from:)` was handed, in order.
    private(set) var restoredStateURLs: [URL] = []

    /// Runs once the state has been read, before the guest resumes — the
    /// seam a test lands a change mid-restore through.
    private var afterRestore: (@Sendable () async -> Void)?

    func setAfterRestore(_ work: @escaping @Sendable () async -> Void) {
        afterRestore = work
    }

    /// What the restore throws, standing in for a saved state VZ refuses.
    private var restoreError: (any Error)?

    func setRestoreError(_ error: any Error) {
        restoreError = error
    }

    func restoreMachineState(from url: URL) async throws {
        calls.append("restoreMachineState")
        restoredStateURLs.append(url)
        if let restoreError { throw restoreError }
        try await engine?.stateRestoring()
        guestState = .restored
        await afterRestore?()
    }

    /// What a resume throws, standing in for a guest VZ will not resume.
    private var resumeError: (any Error)?

    func setResumeError(_ error: any Error) {
        resumeError = error
    }

    /// Runs as a resume begins, before the guest executes — the seam a test
    /// reads what the resume found committed through.
    private var beforeResume: (@Sendable () async -> Void)?

    func setBeforeResume(_ work: @escaping @Sendable () async -> Void) {
        beforeResume = work
    }

    func resume(_ execution: borrowing VMGuestExecution) async throws {
        calls.append("resume")
        await beforeResume?()
        if let resumeError { throw resumeError }
        // A restored session's resume is the call its guest first executes
        // in; any other hands a paused guest back.
        if guestState == .restored {
            try await engine?.guestStarting(.restoredSavedState)
        } else {
            await engine?.guestResumed()
        }
        guestState = .running
    }
}
