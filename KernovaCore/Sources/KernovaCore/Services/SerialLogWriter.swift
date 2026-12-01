import Foundation
import KernovaLogging
import Synchronization

/// Appending writer for a VM's on-disk `serial.log` that bounds its size with
/// single-generation rotation: when the file reaches `maxFileSize` it is
/// renamed to `serial.log.1` (replacing any earlier generation) and a fresh
/// log is started, so a bundle never holds more than roughly twice
/// `maxFileSize` of serial history. A pre-existing log already at the cap is
/// cleared at open rather than archived, so the bound holds from the first
/// write.
///
/// Every file operation addresses the bundle directory the writer opened, by
/// descriptor, so the log follows that directory through a rename or a move
/// and never reaches another directory put at its path.
///
/// The file I/O runs inside one `Mutex`, so `write(_:)` is safe to call from
/// the background queue that drives serial output. After `close()` or a
/// failed open, writes are dropped.
final class SerialLogWriter: Sendable {
    /// Rotation threshold. 10 MB retains dozens of Linux boots' console output
    /// while keeping the worst-case bundle overhead (live file plus one rotated
    /// generation) negligible next to a disk image.
    static let defaultMaxFileSize = 10 * 1024 * 1024

    private let file: Mutex<LogFile>

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "SerialLogWriter")

    /// The log of the bundle directory at `bundleURL`, which must be the one
    /// `fileNumber` numbers (``VMBundleIdentity/fileNumber``) when that is
    /// given; another directory there gets no log.
    init(
        bundleAt bundleURL: URL, fileNumber: UInt64?, label: String,
        maxFileSize: Int = SerialLogWriter.defaultMaxFileSize
    ) {
        var file = LogFile(maxFileSize: maxFileSize, label: label)
        file.openDirectory(at: bundleURL, fileNumber: fileNumber)
        file.open()
        file.clearIfOversized()
        self.file = Mutex(file)
    }

    /// Appends `data` to the log, rotating once the file reaches `maxFileSize`.
    ///
    /// Safe to call from any thread and never blocks the serial reader. A
    /// write error is logged and the chunk dropped; writes after `close()` or
    /// a failed open are dropped silently.
    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        file.withLock { $0.write(data) }
    }

    /// Closes the log file. Subsequent writes are dropped. Idempotent.
    func close() {
        file.withLock {
            $0.close()
            $0.closeDirectory()
        }
    }

    private struct LogFile {
        let maxFileSize: Int
        let label: String

        /// The bundle directory, `-1` when none is open.
        var directory: Int32 = -1
        var handle: FileHandle?
        var fileSize = 0
        /// Set after a failed rotation so the failure logs once, not per chunk.
        var rotationDisabled = false

        init(maxFileSize: Int, label: String) {
            self.maxFileSize = maxFileSize
            self.label = label
        }

        mutating func openDirectory(at bundleURL: URL, fileNumber: UInt64?) {
            let opened = Darwin.open(bundleURL.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard opened >= 0 else {
                let reason = String(cString: strerror(errno))
                SerialLogWriter.logger.log(
                    .warning,
                    "Could not open the bundle of '\(label, privacy: .public)' for its serial log: \(reason, privacy: .public)"
                )
                return
            }
            // `URLResourceKey.fileIdentifierKey`, which numbers the directory,
            // is its inode number.
            var status = stat()
            guard fstat(opened, &status) == 0, fileNumber.map({ UInt64(status.st_ino) == $0 }) ?? true else {
                SerialLogWriter.logger.log(
                    .error,
                    "The directory at the bundle path of '\(label, privacy: .public)' is not its own — writing no serial log"
                )
                Darwin.close(opened)
                return
            }
            directory = opened
        }

        mutating func closeDirectory() {
            if directory >= 0 { Darwin.close(directory) }
            directory = -1
        }

        /// A pre-existing log at or over the cap (from a build without one, or
        /// a run whose rotation was disabled) is cleared, not archived: rotating
        /// it whole would carry an arbitrarily large file as `serial.log.1`,
        /// breaking the twice-the-cap bound exactly when it matters most.
        mutating func clearIfOversized() {
            guard fileSize >= maxFileSize else { return }
            do {
                try handle?.truncate(atOffset: 0)
                fileSize = 0
            } catch {
                SerialLogWriter.logger.log(
                    .warning,
                    "Could not clear oversized serial log for '\(label, privacy: .public)': \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        mutating func write(_ data: Data) {
            guard let handle else { return }

            do {
                try handle.write(contentsOf: data)
                fileSize += data.count
            } catch {
                SerialLogWriter.logger.log(
                    .error,
                    "Failed to write to serial log for '\(label, privacy: .public)': \(error.localizedDescription, privacy: .public)"
                )
                return
            }

            if fileSize >= maxFileSize {
                rotate()
            }
        }

        mutating func open() {
            guard directory >= 0 else { return }
            let descriptor = openat(
                directory, VMBundleLayout.serialLogRelativePath, O_WRONLY | O_CREAT | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else {
                let reason = String(cString: strerror(errno))
                SerialLogWriter.logger.log(
                    .warning,
                    "Could not open serial log for writing for '\(label, privacy: .public)': \(reason, privacy: .public)"
                )
                handle = nil
                fileSize = 0
                return
            }
            let newHandle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            do {
                fileSize = Int(try newHandle.seekToEnd())
            } catch {
                SerialLogWriter.logger.log(
                    .warning,
                    "Could not seek to end of serial log for '\(label, privacy: .public)': \(error.localizedDescription, privacy: .public)"
                )
                fileSize = 0
            }
            handle = newHandle
        }

        mutating func close() {
            do {
                try handle?.close()
            } catch {
                SerialLogWriter.logger.log(
                    .warning,
                    "Failed to close serial log file for '\(label, privacy: .public)': \(error.localizedDescription, privacy: .public)"
                )
            }
            handle = nil
        }

        /// Renames `serial.log` over `serial.log.1` and reopens a fresh live
        /// file. On failure, keeps appending to the oversized file — losing
        /// output would be worse — and disables further rotation attempts for
        /// this writer.
        mutating func rotate() {
            guard !rotationDisabled else { return }
            close()

            if renameat(
                directory, VMBundleLayout.serialLogRelativePath, directory,
                VMBundleLayout.serialLogRotatedRelativePath) != 0
            {
                let reason = String(cString: strerror(errno))
                rotationDisabled = true
                SerialLogWriter.logger.log(
                    .error,
                    "Serial log rotation failed for '\(label, privacy: .public)': \(reason, privacy: .public)"
                )
            }

            open()
        }
    }
}
