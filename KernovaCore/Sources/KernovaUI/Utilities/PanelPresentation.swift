import AppKit
import KernovaCore
import UniformTypeIdentifiers

extension NSOpenPanel {
    /// Presents a pre-configured disk image browser as a sheet on `window`,
    /// handing `completion` the selected URLs unless the user cancels.
    @MainActor
    static func browseDiskImages(
        on window: NSWindow,
        message: String,
        allowsMultipleSelection: Bool = false,
        completion: @escaping @MainActor ([URL]) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = allowsMultipleSelection
        panel.allowedContentTypes = UTType.diskImageTypes
        panel.message = message
        panel.prompt = "Attach"

        panel.beginSheet(on: window) { response in
            guard response == .OK else { return }
            completion(panel.urls)
        }
    }
}

extension NSSavePanel {
    /// Presents the panel as a sheet on `window`, one that leaves the app free
    /// to quit: AppKit turns a quit away, without asking the app, while a sheet
    /// prevents termination
    /// (`NSWindow.preventsApplicationTerminationWhenModal`).
    func beginSheet(on window: NSWindow, completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        preventsApplicationTerminationWhenModal = false
        beginSheetModal(for: window) { completion($0) }
    }
}
