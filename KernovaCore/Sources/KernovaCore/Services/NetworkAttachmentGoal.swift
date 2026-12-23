import Foundation

/// The plan attachment recovery is keeping a device on, with the attempts it
/// has left at it.
///
/// Attempts belong to the goal and only run out: nothing gives one back, and
/// fresh attempts come only with a new goal. A new goal comes only from a
/// ``Cause``, none of which an attach of Kernova's own produces, or from a
/// plan that differs (``init(_:replacing:)``). A class, so no copy taken
/// earlier can restore spent attempts.
@MainActor
final class NetworkAttachmentGoal {
    /// What earns a plan fresh attempts whether or not it changed.
    enum Cause: String {
        /// The user asked for the network now.
        case reconnect
        /// The user's network choice changed.
        case configurationChange = "configuration change"
        /// The guest began to run (``VMInstance/guestBeganRunning()``).
        case activation
    }

    /// The pause, in seconds, before each attempt after the first. A timer
    /// paces them because `VZBridgedNetworkInterface.networkInterfaces` can
    /// lag the dynamic-store event announcing an interface, and has no change
    /// notification of its own.
    private static let retryDelays: [TimeInterval] = [1, 2, 4, 8, 16, 32]

    /// `nil` when this build cannot attach the user's choice, which leaves
    /// nothing to attempt.
    let plan: NetworkAttachmentPlan?

    private var remainingDelays: ArraySlice<TimeInterval>

    /// The attempt under way: waiting out its delay, or materializing its
    /// network.
    private var attempt: Task<Void, Never>?

    private init(_ plan: NetworkAttachmentPlan?) {
        self.plan = plan
        remainingDelays = plan == nil ? [] : Self.retryDelays[...]
    }

    convenience init(_ plan: NetworkAttachmentPlan?, for _: Cause) {
        self.init(plan)
    }

    /// The goal that replaces `previous` now that the choice resolves to
    /// `plan`; `nil` when that is the plan `previous` already pursues.
    convenience init?(_ plan: NetworkAttachmentPlan?, replacing previous: NetworkAttachmentGoal) {
        guard plan != previous.plan else { return nil }
        self.init(plan)
    }

    var isAttempting: Bool { attempt != nil }

    /// Spends the next delay; `nil` once the attempts have run out.
    func spendDelay() -> TimeInterval? { remainingDelays.popFirst() }

    func attemptBegan(_ task: Task<Void, Never>) {
        assert(attempt == nil, "One attempt at a time")
        attempt = task
    }

    func attemptEnded() { attempt = nil }

    /// Cancels the attempt under way. Its task reads the cancellation on the
    /// main actor before it acts, so it does nothing after this returns.
    func abandon() {
        attempt?.cancel()
        attempt = nil
    }
}
