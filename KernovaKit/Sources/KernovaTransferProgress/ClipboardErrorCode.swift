/// Why a drop did not land in the guest, as the guest reported it.
public enum ClipboardErrorCode: Sendable {
    /// The guest has no room to write a dropped file into its Downloads folder.
    case dropDiskFull

    /// The guest could not write into its Downloads folder — the guest user has
    /// not granted the agent access to it.
    case dropDownloadsDenied

    /// A dropped file did not reach the guest's Downloads folder, for a reason
    /// with no more specific code.
    case dropFailed

    /// A dropped item's bytes arrived but the guest could not unpack them.
    case dropUnpackFailed
}
