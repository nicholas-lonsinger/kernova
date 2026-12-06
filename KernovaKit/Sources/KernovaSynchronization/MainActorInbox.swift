/// Work sent from any thread, run on the main actor in the order it was sent — never inline: work sent from the
/// main actor runs after its sender returns.
///
/// It asserts no isolation, so the order holds in a process serving its main queue with `dispatchMain()`, where
/// `MainActor.assumeIsolated` in a main-queue block traps under the runtime's legacy executor check.
public final class MainActorInbox: Sendable {
    private let pending = Locked<[@MainActor @Sendable () -> Void]>([])

    /// An empty inbox.
    public init() {}

    /// Queues `work` behind everything sent before it. A send into an empty inbox schedules the drain that runs it.
    public func send(_ work: @escaping @MainActor @Sendable () -> Void) {
        let wasEmpty = pending.withLock { pending -> Bool in
            pending.append(work)
            return pending.count == 1
        }
        guard wasEmpty else { return }
        Task { @MainActor in self.drain() }
    }

    /// Runs everything sent before this drain began, in the order sent; what is sent while it runs waits for the
    /// drain that send schedules.
    @MainActor
    private func drain() {
        let batch = pending.withLock { pending in
            defer { pending = [] }
            return pending
        }
        for work in batch { work() }
    }
}
