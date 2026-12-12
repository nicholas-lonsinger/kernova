/// Why the far side's files are not published on a side's clipboard: `ClipboardCapability.FilesAbsence`.
public enum ClipboardFilesAbsence: Error, Sendable, Equatable {
    /// A Linux peer: `fusermount3`, which mounts the folder they are pasted from, is not installed.
    case fuseMissing
    /// A Linux peer: the folder they are pasted from could not be mounted.
    case mountFailed
}
