import Foundation
import KernovaClipboardItems
import KernovaStaging

extension ClipboardFileStaging {
    /// This process's root for clipboard staging, the host's and the macOS
    /// guest agent's alike, whose process end and next launch withdraw every
    /// item of the general pasteboard whose file lands in what they leave or
    /// remove (``ClipboardStagingRetirement``).
    public static let processRoot = ProcessStagingRoot(
        parent: FileManager.default.temporaryDirectory.appendingPathComponent(
            "KernovaClipboardStaging", isDirectory: true),
        retirement: ClipboardStagingRetirement())
}
