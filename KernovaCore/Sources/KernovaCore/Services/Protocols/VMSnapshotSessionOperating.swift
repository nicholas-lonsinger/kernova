import Foundation

/// The VZ operations that pause, resume, save or restore one live session's
/// guest — a pause, a suspend, a snapshot capture, and the restore of a saved
/// state alike.
///
/// `pauseIfRunning`/`resumeIfPaused` answer VZ's own `state`, and say whether
/// they acted.
///
/// What pauses the guest takes a ``VMGuestPause``, and what has it execute a
/// ``VMGuestExecution``, so no path pauses or resumes a guest without the
/// record of it, or resumes one whose session is not marked unsettled.
package protocol VMSnapshotSessionOperating: Sendable {
    func pause(_ grant: borrowing VMGuestPause) async throws
    /// Pauses the guest when VZ reports it running, answering whether it did.
    func pauseIfRunning(_ grant: borrowing VMGuestPause) async throws -> Bool
    /// Resumes the guest when VZ reports it paused, answering whether it did.
    func resumeIfPaused(_ execution: borrowing VMGuestExecution) async throws -> Bool
    /// Writes the guest's state into `url`. Only ``VMLiveStateCapture`` holds
    /// a ``VMLiveStateCapture/SaveGrant``, so every save is one of its entry
    /// points, which take the passthrough accessories off first.
    func saveMachineState(to url: URL, _ grant: VMLiveStateCapture.SaveGrant) async throws
    func restoreMachineState(from url: URL) async throws
    func resume(_ execution: borrowing VMGuestExecution) async throws
    /// Detaches the USB device carrying `uuid`. A save calls it for every
    /// passthrough accessory before writing state — see
    /// ``VMLiveStateCapture/suspendState(_:session:to:)``.
    func detachUSBDevice(uuid: UUID) async throws
}
