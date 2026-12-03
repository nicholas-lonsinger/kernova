import Foundation

/// How every surface shows a VM's state — the app's rows, header, tint,
/// tooltip and spinner, `kernova`'s text, the Shortcuts subtitle — derived
/// from its ``VMStateReport`` by one rule:
///
/// The status says what the VM is; what Kernova is doing to it, then what
/// Kernova owes it, stand beside the status and never in its place. The tint
/// is the status's own while nothing stands beside it and the VM's network is
/// the one chosen, and the warning color otherwise; the spinner turns exactly
/// while Kernova is doing something.
public struct VMStatePresentation: Equatable, Sendable {
    /// What the VM is, the status line's first part.
    public let status: VMStatus
    /// The status line's parts, in order: the status, the operation, each
    /// work owed.
    public let parts: [String]
    /// The operation's name, `nil` while none holds the VM — what a spinner
    /// stands for and what a view waiting on it is labelled with.
    public let activity: String?
    public let tint: VMStatusTint
    /// The sentences the parts that need one carry, in the parts' order,
    /// then the network notice's.
    public let notes: [String]

    /// The status line.
    public var text: String { parts.joined(separator: " \u{00B7} ") }

    /// Whether a spinner turns: Kernova is doing something to the VM.
    public var isBusy: Bool { activity != nil }

    /// Whether nothing stands beside the status.
    public var showsStatusAlone: Bool { parts.count == 1 }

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
        let besides = [activity].compactMap(\.self) + owed.map(\.displayName)
        let offNetwork = network.map { !$0.isOnChosenNetwork } ?? false
        let tint = besides.isEmpty && !offNetwork ? status.tint : .warning
        let notes =
            [status.note(failureMessage: failureMessage)].compactMap(\.self)
            + owed.compactMap(\.note) + [networkNotice].compactMap(\.self)
        return VMStatePresentation(
            status: status, parts: [status.displayName] + besides, activity: activity, tint: tint, notes: notes)
    }
}

extension VMStatus {
    /// The color this status is shown in while nothing stands beside it.
    fileprivate var tint: VMStatusTint {
        switch self {
        case .stopped: .stopped
        case .initialBoot, .suspended, .preparing: .warning
        case .failed: .error
        case .running: .running
        case .paused: .pausedInMemory
        case .heldByAnotherCopy: .heldByAnotherCopy
        }
    }

    /// The sentence this status needs beside its name, `nil` for one whose
    /// name says it all.
    fileprivate func note(failureMessage: String?) -> String? {
        switch self {
        case .initialBoot: "Start sets up its guest first."
        case .failed: failureMessage
        case .suspended: "Its state is saved to disk."
        case .paused: "Its guest is paused in memory."
        case .heldByAnotherCopy: "Another copy of Kernova is using it."
        case .stopped, .running, .preparing: nil
        }
    }
}

extension VMOwedWork {
    /// The sentence this work needs beside its name, `nil` for one whose name
    /// says it all.
    fileprivate var note: String? {
        switch self {
        case .restart: "Kernova starts it again once its guest shuts down."
        case .start, .resume, .baselineRevert, .pauseForSleep, .resumeAfterWake, .removableMediaUpdate,
            .usbAccessoryAttach, .request:
            nil
        }
    }
}
