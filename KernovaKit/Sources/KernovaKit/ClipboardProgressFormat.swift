import Foundation
import KernovaTransferProgress

/// Display strings for the clipboard transfer readout.
public enum ClipboardProgressFormat {
    /// Headline naming what the transfer does or did, and the machine on the
    /// other end: "Sending to “Ubuntu”…" while it runs, "Sent to “Ubuntu”" once
    /// it completed, "Sending to “Ubuntu” cancelled" once cancelled.
    ///
    /// The gesture names what outbound bytes are for: under `.dragOut` they are
    /// files the user dragged onto the peer. Inbound reads the same for every
    /// gesture.
    ///
    /// The trailing ellipsis marks work still under way, matching the system's own
    /// "Copying…" progress titles — not the HIG's gathers-more-input ellipsis,
    /// which applies to commands.
    public static func headline(_ readout: ClipboardTransferReadout) -> String {
        let snapshot = readout.snapshot
        let peer = "“\(snapshot.peerName)”"
        let (running, completed): (String, String) =
            switch (snapshot.direction, snapshot.gesture) {
            case (.inbound, _): ("Receiving from \(peer)", "Received from \(peer)")
            case (.outbound, .dragOut): ("Copying to \(peer)", "Copied to \(peer)")
            case (.outbound, .paste), (.outbound, .peerAsk), (.outbound, .copy), (.outbound, .forward),
                (.outbound, .drop):
                ("Sending to \(peer)", "Sent to \(peer)")
            }
        switch readout {
        case .running: return "\(running)…"
        case .ended(let end):
            switch end.ending {
            case .completed: return completed
            case .cancelled: return "\(running) cancelled"
            }
        }
    }

    /// What the readout says of a running operation none of whose transfers has
    /// begun ("Waiting for “Ubuntu” to start receiving"), or `nil` once one has
    /// or it ended: that the far side has not started, and nothing of why.
    public static func waitingNote(_ readout: ClipboardTransferReadout) -> String? {
        guard case .running(let snapshot) = readout, !snapshot.hasBegun else { return nil }
        switch snapshot.direction {
        case .inbound: return "Waiting for “\(snapshot.peerName)” to start sending"
        case .outbound: return "Waiting for “\(snapshot.peerName)” to start receiving"
        }
    }

    /// Progress through the operation's files ("2 of 5" — a folder's file nodes
    /// count individually), or `nil` for a single-file transfer.
    public static func itemCounter(completed: Int, total: Int) -> String? {
        guard total > 1 else { return nil }
        // Counts the file currently streaming as the one in progress, so a
        // delivered count of 2 of 5 reads as "3 of 5".
        let position = min(completed + 1, total)
        return "\(position) of \(total)"
    }

    /// What is live behind the readout ("2 more transfers pending"), or `nil`
    /// when the bar on screen is the whole of the work.
    ///
    /// "Pending" rather than "queued": what it counts is already running, where
    /// only one readout can be shown.
    public static func pendingNote(count: Int) -> String? {
        guard count > 0 else { return nil }
        return "\(count) more transfer\(count == 1 ? "" : "s") pending"
    }

    /// Throughput ("1.2 GB/s"), or `nil` before an estimate exists.
    static func speed(bytesPerSecond: Double?) -> String? {
        guard let bytesPerSecond, bytesPerSecond > 0 else { return nil }
        let bytes = ByteCountFormatter.string(
            fromByteCount: Int64(clamping: Int(bytesPerSecond.rounded())), countStyle: .file)
        return "\(bytes)/s"
    }

    /// Bytes so far against the operation's total, with the current speed in
    /// parentheses ("47.6 MB of 3.03 GB (7.8 MB/s)") — Safari's download-list
    /// phrasing.
    ///
    /// Drops the parenthetical before a speed estimate exists.
    static func byteProgress(
        bytesTransferred: UInt64, totalBytes: UInt64, bytesPerSecond: Double?
    ) -> String {
        let transferred = ByteCountFormatter.string(
            fromByteCount: Int64(clamping: bytesTransferred), countStyle: .file)
        let total = ByteCountFormatter.string(
            fromByteCount: Int64(clamping: totalBytes), countStyle: .file)
        var line = "\(transferred) of \(total)"
        if let speed = speed(bytesPerSecond: bytesPerSecond) {
            line += " (\(speed))"
        }
        return line
    }

    /// The readout's byte line for `snapshot`, or `nil` when it does not know
    /// its bytes.
    public static func byteProgress(_ snapshot: ClipboardProgressSnapshot) -> String? {
        guard snapshot.bytesKnown else { return nil }
        return byteProgress(
            bytesTransferred: snapshot.bytesTransferred, totalBytes: snapshot.totalBytes,
            bytesPerSecond: snapshot.bytesPerSecond)
    }

    /// Time remaining in Safari's download phrasing ("6 minutes, 27 seconds
    /// remaining"), or `nil` when it can't be estimated.
    public static func timeRemaining(seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        func unit(_ count: Int, _ name: String) -> String {
            "\(count) \(name)\(count == 1 ? "" : "s")"
        }
        let total = max(1, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        var parts: [String] = []
        if hours > 0 {
            parts.append(unit(hours, "hour"))
            if minutes > 0 { parts.append(unit(minutes, "minute")) }
        } else if minutes > 0 {
            parts.append(unit(minutes, "minute"))
            parts.append(unit(total % 60, "second"))
        } else {
            parts.append(unit(total, "second"))
        }
        return parts.joined(separator: ", ") + " remaining"
    }

    /// Percent complete ("42%"), floored so it never reads 100 % before the
    /// operation actually finishes.
    public static func percent(fraction: Double) -> String {
        let clamped = min(1, max(0, fraction))
        return "\(Int(clamped * 100))%"
    }

    /// What a surface summing up `count` transfers calls them ("3 transfers").
    public static func groupHeadline(count: Int) -> String {
        "\(count) transfer\(count == 1 ? "" : "s")"
    }

    /// One-line summary of `count` transfers at `fraction` together, for the accessibility label of a surface
    /// that sums them up.
    public static func groupSummary(count: Int, fraction: Double) -> String {
        "\(groupHeadline(count: count)) — \(percent(fraction: fraction))"
    }

    /// One-line summary for a tooltip and the readout's accessibility label,
    /// with `pendingBehind` more transfers running where it is the one shown.
    public static func summary(_ readout: ClipboardTransferReadout, pendingBehind: Int) -> String {
        let snapshot = readout.snapshot
        var parts = [headline(readout), percent(fraction: snapshot.fractionComplete)]
        if let waiting = waitingNote(readout) {
            parts.append(waiting)
        }
        if let counter = itemCounter(
            completed: snapshot.filesCompleted, total: snapshot.fileCount)
        {
            parts.append(counter)
        } else if let name = snapshot.currentItemName {
            parts.append(name)
        }
        if let pending = pendingNote(count: pendingBehind) {
            parts.append(pending)
        }
        return parts.joined(separator: " — ")
    }
}
