import KernovaTransferProgress

/// What each of a drop's or a drag out's items came to as it ended, and the ``ItemAccount`` of them all, which each
/// item's end changes in constant time.
struct ItemTally {
    /// What one item came to.
    enum Outcome: Equatable {
        /// Written where it was dropped: in `folder` on this side, nil when it landed on the far side.
        case landed(folder: String?)
        /// Failed as `failure` where it was dropped: in `folder` on this side, nil when it lands on the far side;
        /// `promised` when the item is a promise.
        case failed(ItemPullFailure, folder: String?, promised: Bool)
    }

    /// Each ended item's outcome, by index: an item is landed or failed, never both.
    private(set) var outcomes: [Int: Outcome] = [:]
    private var counts = ItemAccount(items: 0)
    /// The entry each item that could not be read named, by index; nil for an item that named none. A subscript
    /// assignment of nil would drop the item.
    private var unreadable: [Int: ItemEntry?] = [:]
    /// The entry each item that could not be written named, by index, as ``unreadable`` holds them.
    private var unwritable: [Int: ItemEntry?] = [:]
    /// How many items landed in each folder.
    private var landedIn: [String: Int] = [:]
    /// How many items were refused in each folder.
    private var refusedIn: [String: Int] = [:]
    /// How many folders hold both a landed item and a refused one.
    private var foldersLandedAndRefused = 0
    /// How many refused items are promises.
    private var refusedPromises = 0

    /// Records that item `index` came to `outcome`, in place of any outcome it came to before.
    mutating func record(_ outcome: Outcome, at index: Int) {
        if let previous = outcomes.updateValue(outcome, forKey: index) { count(previous, at: index, by: -1) }
        count(outcome, at: index, by: 1)
    }

    /// Whether item `index` has ended.
    func hasEnded(_ index: Int) -> Bool { outcomes[index] != nil }

    /// How many items have ended.
    var ended: Int { outcomes.count }

    /// Whether any item failed.
    var hasFailures: Bool { counts.landed < outcomes.count }

    /// The account of `items` items.
    func account(items: Int) -> ItemAccount {
        var account = counts
        account.items = items
        account.unreadable = Self.failedItems(unreadable)
        account.unwritable = Self.failedItems(unwritable)
        account.refusedBesideLanded = foldersLandedAndRefused > 0
        account.refusedPromise = refusedPromises > 0
        return account
    }

    /// The items `entries` holds, with the entry the one named when there is one.
    private static func failedItems(_ entries: [Int: ItemEntry?]) -> FailedItems {
        guard let first = entries.first else { return .none }
        return entries.count == 1 ? .one(entry: first.value) : .several(count: entries.count)
    }

    private mutating func count(_ outcome: Outcome, at index: Int, by delta: Int) {
        switch outcome {
        case .landed(let folder):
            counts.landed += delta
            if let folder { countFolder(folder, landed: delta, refused: 0) }
        case .failed(.refused, let folder, let promised):
            counts.refused += delta
            if promised { refusedPromises += delta }
            if let folder { countFolder(folder, landed: 0, refused: delta) }
        case .failed(.unreadable(let entry), _, _): Self.count(entry, at: index, by: delta, in: &unreadable)
        case .failed(.unwritable(let entry), _, _): Self.count(entry, at: index, by: delta, in: &unwritable)
        case .failed(.unsupplied, _, _): counts.unsupplied += delta
        case .failed(.failed, _, _), .failed(.changed, _, _): counts.failed += delta
        }
    }

    private static func count(_ entry: ItemEntry?, at index: Int, by delta: Int, in entries: inout [Int: ItemEntry?]) {
        if delta > 0 { entries.updateValue(entry, forKey: index) } else { entries.removeValue(forKey: index) }
    }

    private mutating func countFolder(_ folder: String, landed: Int, refused: Int) {
        let before = (landedIn[folder, default: 0], refusedIn[folder, default: 0])
        let after = (before.0 + landed, before.1 + refused)
        landedIn[folder] = after.0 == 0 ? nil : after.0
        refusedIn[folder] = after.1 == 0 ? nil : after.1
        let held = before.0 > 0 && before.1 > 0
        let holds = after.0 > 0 && after.1 > 0
        if held != holds { foldersLandedAndRefused += holds ? 1 : -1 }
    }
}
