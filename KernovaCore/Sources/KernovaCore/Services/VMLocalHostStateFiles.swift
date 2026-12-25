import Foundation
import KernovaLogging

/// Where this Mac keeps the part of each VM's host state its bundle does not
/// hold (``VMLocalHostState``): one file per VM in a directory of Kernova's
/// own, outside every bundle.
///
/// An entry answers for the VM only while its bundle is the directory the
/// entry was kept for (``VMBundleIdentity/fileNumber``), so a copy of the
/// bundle, which is another directory, starts as a new VM does.
///
/// Read and written only inside a coordinated access to the VM's bundle
/// (``VMBundleFileAccessing``), which is what orders one copy of Kernova's
/// write against another's read: a file, not a preference, so the next read
/// in any process sees the write.
package struct VMLocalHostStateFiles: Sendable {
    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "VMLocalHostStateFiles")

    /// The directory every copy of the app shares, beside the library.
    package static let productionDirectory = URL.applicationSupportDirectory
        .appendingPathComponent("Kernova", isDirectory: true)
        .appendingPathComponent("LocalHostState", isDirectory: true)

    let directory: URL

    /// Touches no disk; the directory is made by the first entry kept.
    package init(directory: URL) {
        self.directory = directory
    }

    /// One VM's file.
    private struct Entry: Codable {
        /// The number of the bundle directory the rest was kept for.
        let directory: UInt64
        let startsAutomaticallyOnLaunch: Bool
        let clipboardPassthroughEnabled: Bool
    }

    private func entryURL(ofVM id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }

    /// What is kept for VM `id` while its bundle is the directory `fileNumber`
    /// numbers; a new VM's for any other directory, and for an entry that
    /// cannot be read.
    func state(ofVM id: UUID, inDirectory fileNumber: UInt64) -> VMLocalHostState {
        let data: Data
        do {
            data = try Data(contentsOf: entryURL(ofVM: id))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return VMLocalHostState()
        } catch {
            Self.logger.log(
                .error,
                "Could not read the local host state kept for \(id, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return VMLocalHostState()
        }
        do {
            let entry = try JSONDecoder().decode(Entry.self, from: data)
            guard entry.directory == fileNumber else { return VMLocalHostState() }
            return VMLocalHostState(
                startsAutomaticallyOnLaunch: entry.startsAutomaticallyOnLaunch,
                clipboardPassthroughEnabled: entry.clipboardPassthroughEnabled)
        } catch {
            Self.logger.log(
                .error,
                "Could not decode the local host state kept for \(id, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            return VMLocalHostState()
        }
    }

    /// Keeps `state` as ``state(ofVM:inDirectory:)`` answers it for VM `id`
    /// in the directory `fileNumber` numbers, in place of whatever was kept
    /// for the VM. A new VM's is kept as no entry.
    func keep(_ state: VMLocalHostState, ofVM id: UUID, inDirectory fileNumber: UInt64) throws {
        let url = entryURL(ofVM: id)
        guard state != VMLocalHostState() else {
            do {
                try FileManager.default.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Nothing was kept.
            }
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let entry = Entry(
            directory: fileNumber, startsAutomaticallyOnLaunch: state.startsAutomaticallyOnLaunch,
            clipboardPassthroughEnabled: state.clipboardPassthroughEnabled)
        try JSONEncoder().encode(entry).write(to: url, options: .atomic)
    }
}
