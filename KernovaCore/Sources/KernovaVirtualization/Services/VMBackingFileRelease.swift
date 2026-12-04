import Foundation
import KernovaCore
import KernovaKit
import KernovaLogging
import Virtualization

/// The wait between a VM's sessions: for another process to let go of the
/// files the next session writes.
///
/// Virtualization runs each VM in a process of its own, which holds an
/// advisory lock on every file the VM writes and lets go of the last only as
/// it exits — after Kernova has released the `VZVirtualMachine`, by more the
/// more guest memory there is to tear down. No Virtualization API reports
/// that exit, and a start that reaches a file still locked is refused as an
/// invalid configuration, so a bring-up starts its VM only once the locks are
/// seen gone (docs/research/2026-12-03-vz-backing-file-locks.md).
///
/// A file the VM only reads is not waited for: Virtualization shares its lock
/// on one, so a session going away refuses nothing.
enum VMBackingFileRelease {
    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "VMBackingFileRelease")

    /// How long a bring-up waits before it ends on the lock.
    static let deadline: Duration = .seconds(5)

    /// How long the wait leaves between two looks at the locks.
    private static let pollInterval: Duration = .milliseconds(10)

    /// Returns once no other process holds a lock on any of `files`, off the
    /// caller's actor: each look opens the files.
    ///
    /// A file that cannot be opened counts as free, and what is wrong with it
    /// is Virtualization's to report.
    ///
    /// - Throws: ``VirtualizationError/fileLockHeld(label:)`` naming a file
    ///   still locked at ``deadline``, or when the task is cancelled first —
    ///   the lock is why the bring-up ended either way.
    @concurrent
    static func wait(for files: [URL], ofVMNamed name: String, bundleURL: URL) async throws {
        let clock = ContinuousClock()
        let start = clock.now
        while let held = files.first(where: { (try? ExclusiveFileLock.isHeld(at: $0)) == true }) {
            guard clock.now - start < deadline, (try? await clock.sleep(for: pollInterval)) != nil else {
                logger.log(
                    .error,
                    "Another process still holds a lock on '\(held.path(percentEncoded: false), privacy: .public)' after \(String(describing: clock.now - start), privacy: .public); not starting '\(name, privacy: .public)'"
                )
                throw VirtualizationError.fileLockHeld(label: label(for: held, bundleURL: bundleURL))
            }
        }
        let waited = clock.now - start
        if waited >= pollInterval {
            logger.log(
                .notice,
                "Waited \(String(describing: waited), privacy: .public) for another process to release the files of '\(name, privacy: .public)'"
            )
        }
    }

    /// What the lock-held error calls `file`: its name when it lies outside
    /// the VM's bundle, `nil` for one of the VM's own files.
    private static func label(for file: URL, bundleURL: URL) -> String? {
        let bundlePath = bundleURL.standardizedFileURL.path(percentEncoded: false)
        let filePath = file.standardizedFileURL.path(percentEncoded: false)
        let bundlePrefix = bundlePath.hasSuffix("/") ? bundlePath : bundlePath + "/"
        return filePath.hasPrefix(bundlePrefix) ? nil : file.lastPathComponent
    }
}

extension VZVirtualMachineConfiguration {
    /// The files this configuration has Virtualization write: the platform's
    /// auxiliary storage or EFI variable store, and every disk image attached
    /// read-write, to the storage bus or a USB controller.
    var writableBackingFiles: [URL] {
        var files: [URL] = []
        if let auxiliaryStorage = (platform as? VZMacPlatformConfiguration)?.auxiliaryStorage {
            files.append(auxiliaryStorage.url)
        }
        if let variableStore = (bootLoader as? VZEFIBootLoader)?.variableStore {
            files.append(variableStore.url)
        }
        let usbDevices = usbControllers.flatMap { ($0 as? VZXHCIControllerConfiguration)?.usbDevices ?? [] }
        let storage = storageDevices + usbDevices.compactMap { $0 as? VZStorageDeviceConfiguration }
        for device in storage {
            if let image = device.attachment as? VZDiskImageStorageDeviceAttachment, !image.isReadOnly {
                files.append(image.url)
            }
        }
        return files
    }
}
