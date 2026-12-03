import Foundation

/// How every surface shows a VM's state — the app's rows, header, tint,
/// tooltip and spinner, `kernova`'s text, the Shortcuts subtitle — derived
/// from its ``VMStateReport`` by one rule:
///
/// The status line names what Kernova is doing to the VM while it is doing
/// something, and what the VM is otherwise; the failure recorded of it, then
/// each request someone made that Kernova still owes, stand beside either.
/// The tint is the status's own — the error color while a failure is
/// recorded — while nothing holds the VM, nothing is owed and its network is
/// the one chosen, and the warning color otherwise; the spinner turns
/// exactly while Kernova is doing something.
public struct VMStatePresentation: Equatable, Sendable {
    /// What the VM is.
    public let status: VMStatus
    /// The status line's parts, in order: the operation's name or the
    /// status's, the failure's, then each request owed.
    public let parts: [String]
    /// The operation's name, `nil` while none holds the VM — what a spinner
    /// stands for and what a view waiting on it is labelled with.
    public let activity: String?
    public let tint: VMStatusTint
    /// The sentences the parts that need one carry, in the parts' order,
    /// then the network notice's.
    public let notes: [String]

    /// The status line. Its parts are joined by a comma, so the line stays
    /// one unit inside a line that joins facts with a middle dot.
    public var text: String { parts.joined(separator: ", ") }

    /// Whether a spinner turns: Kernova is doing something to the VM.
    public var isBusy: Bool { activity != nil }

    /// Whether the line names the status alone: nothing holds the VM, no
    /// failure is recorded and nothing is owed.
    public var showsStatusAlone: Bool { activity == nil && parts.count == 1 }

    /// The status line, then its notes on a line of their own.
    public var toolTip: String {
        notes.isEmpty ? text : text + "\n" + notes.joined(separator: " ")
    }
}

/// The color a VM's state is shown in, by role.
public enum VMStatusTint: Sendable, Equatable {
    case stopped
    case running
    case pausedInMemory
    case warning
    case error
    case heldByAnotherCopy
}

extension VMStateReport {
    /// This report as every surface shows it, with `networkNotice` — what the
    /// app says of a ``network`` off the chosen network — closing its notes.
    public func presentation(networkNotice: String? = nil) -> VMStatePresentation {
        let activity = operation?.displayName
        let offNetwork = network.map { !$0.isOnChosenNetwork } ?? false
        let ownTint = failure == nil ? status.tint : .error
        let tint = activity == nil && owed.isEmpty && !offNetwork ? ownTint : .warning
        // The status's sentence goes with the status's name.
        let lead = activity == nil ? status.note : nil
        let notes =
            [lead, failure?.message].compactMap(\.self) + owed.compactMap(\.note) + [networkNotice].compactMap(\.self)
        let parts = [activity ?? status.displayName] + [failure?.kind.displayName].compactMap(\.self)
        return VMStatePresentation(
            status: status, parts: parts + owed.map(\.displayName), activity: activity, tint: tint, notes: notes)
    }
}

extension VMStatus {
    /// The color this status is shown in while nothing holds the VM and
    /// nothing is owed.
    fileprivate var tint: VMStatusTint {
        switch self {
        case .stopped: .stopped
        case .initialBoot, .suspended, .preparing: .warning
        case .running: .running
        case .paused: .pausedInMemory
        case .heldByAnotherCopy: .heldByAnotherCopy
        }
    }

    /// The sentence this status's name needs, `nil` for one whose name says
    /// it all.
    fileprivate var note: String? {
        switch self {
        case .initialBoot: "Start sets up its guest first."
        case .suspended: "Its state is saved to disk."
        case .paused: "Its guest is paused in memory."
        case .stopped, .running, .heldByAnotherCopy, .preparing: nil
        }
    }
}

extension VMOwedWork {
    /// The sentence this work needs beside its name, `nil` for one whose name
    /// says it all.
    fileprivate var note: String? {
        switch self {
        case .restart: "Kernova starts it again once its guest shuts down."
        case .start, .resume, .takeSnapshot, .clone: nil
        }
    }
}
