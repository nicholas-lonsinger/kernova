import Foundation

/// One change to a VM's shared-directory list.
///
/// A share carries no label or note of its own: its name is the folder's, which
/// is also what the guest mounts by — so `path` identifies a share as well as
/// its id does, and is what a client with no ids to hand names one by.
///
/// Adding is on the wire where a picked disk is not: the app obtains the grant
/// for `path` and mints the bookmark, which a sandboxed client holds nothing to
/// hand over.
public enum SharedDirectoryEdit: Codable, Sendable, Hashable {
    /// Shares `path` with the guest, skipping a folder the VM already shares
    /// that way and refusing one it shares with the other access.
    case add(path: String, readOnly: Bool)
    /// Drops the entry the folder at `path` fills.
    case removePath(path: String)
}

/// One change to the USB accessories a VM's guest holds.
///
/// Both sides name a device the caller got from a list: `accessory` is an
/// `AAUSBAccessory.registryID` from the available list, and `device` the
/// attachment UUID from the attached one. Neither survives a replug or a
/// restart, which is why nothing persists either.
public enum USBAccessoryEdit: Codable, Sendable, Hashable {
    /// Passes the accessory through to the guest.
    case attach(accessory: UInt64)
    /// Takes the accessory back off the guest.
    case detach(device: UUID)
}
