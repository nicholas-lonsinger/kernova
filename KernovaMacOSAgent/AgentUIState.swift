import Foundation

/// Clipboard sharing state for display in the menu.
///
/// `enabled` / `disabled` say whether a connection carries the clipboard; every
/// other case records the most recent flow event, each set at the moment it
/// starts rather than on completion. A flow event overwrites `enabled`, and
/// only the connection's end sets `disabled`. What fails is no activity: a
/// paste whose transfer failed is reported on the agent's transfer reporter,
/// and every refusal the clipboard raises is told to the host.
enum ClipboardActivity: Equatable, Sendable {
    /// A connection carries the clipboard, and nothing has crossed on it yet.
    case enabled
    /// The guest's local clipboard was offered to the host (a local copy).
    case offeredToHost
    /// The host offered its clipboard to the guest (a remote copy); the guest
    /// registered lazy promises but pulled no bytes.
    case offeredFromHost
    /// The host pulled the guest's clipboard bytes (an outbound stream started).
    ///
    /// The host pulls when anything on the Mac reads what the guest's offer
    /// promised there — a paste, or another app reading the clipboard — and the
    /// guest can't tell which.
    case sentToHost
    /// An inbound paste from the host was materialized on the guest pasteboard.
    case receivedFromHost
    /// No connection carries the clipboard: the host's policy has it off, or
    /// the connection to the host is down.
    case disabled
}
