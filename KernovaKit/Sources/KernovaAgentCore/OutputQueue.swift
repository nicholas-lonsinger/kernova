import DequeModule

/// An endpoint's queue of outputs for its driver, polled in the order they
/// were appended. The one place receive-side coalescing lives: an
/// output appended under a slot replaces that slot's pending one in place, so
/// a far side sending snapshots in a tight loop costs one output per drain.
struct OutputQueue<Output: Sendable, Slot: Hashable & Sendable>: Sendable {
    private var outputs: Deque<Output> = []
    /// Outputs polled so far: the sequence number of `outputs.first`.
    private var polled = 0
    /// The unpolled coalescing outputs, each by its sequence number.
    private var pending: [(slot: Slot, sequence: Int)] = []

    /// Appends `output`, replacing the unpolled one of `slot` when there is one.
    mutating func append(_ output: Output, coalescing slot: Slot? = nil) {
        guard let slot else { return outputs.append(output) }
        if let entry = pending.first(where: { $0.slot == slot }) {
            outputs[entry.sequence - polled] = output
            return
        }
        pending.append((slot: slot, sequence: polled + outputs.count))
        outputs.append(output)
    }

    #if DEBUG
    /// Outputs not yet polled.
    var countForTesting: Int { outputs.count }
    #endif

    /// Takes the oldest output.
    mutating func poll() -> Output? {
        guard let output = outputs.popFirst() else { return nil }
        pending.removeAll { $0.sequence == polled }
        polled += 1
        return output
    }
}

/// An output queue whose outputs never coalesce.
enum NoSlot: Hashable, Sendable {}
