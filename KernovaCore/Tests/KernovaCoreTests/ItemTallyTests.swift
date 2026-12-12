import KernovaTestSupport
import KernovaTransferProgress
import Testing

@testable import KernovaCore

/// The item tally's account, kept as each item ends, against the account worked out from scratch from what every
/// item came to last.
@Suite("ItemTally", .caseScoped)
struct ItemTallyTests {
    /// The account of `outcomes`, a gesture of `items` items, counted from scratch.
    private static func account(of outcomes: [Int: ItemTally.Outcome], items: Int) -> ItemAccount {
        var account = ItemAccount(items: items)
        var landedIn: Set<String> = []
        var refusedIn: Set<String> = []
        var unreadEntries: [ItemEntry?] = []
        var unwrittenEntries: [ItemEntry?] = []
        for outcome in outcomes.values {
            switch outcome {
            case .landed(let folder):
                account.landed += 1
                if let folder { landedIn.insert(folder) }
            case .failed(.refused, let folder, let promised):
                account.refused += 1
                if let folder { refusedIn.insert(folder) }
                if promised { account.refusedPromise = true }
            case .failed(.unreadable(let entry), _, _): unreadEntries.append(entry)
            case .failed(.unwritable(let entry), _, _): unwrittenEntries.append(entry)
            case .failed(.unsupplied, _, _): account.unsupplied += 1
            case .failed(.failed, _, _), .failed(.changed, _, _): account.failed += 1
            }
        }
        account.unreadable = failedItems(unreadEntries)
        account.unwritable = failedItems(unwrittenEntries)
        account.refusedBesideLanded = !landedIn.isDisjoint(with: refusedIn)
        return account
    }

    private static func failedItems(_ entries: [ItemEntry?]) -> FailedItems {
        switch entries.count {
        case 0: .none
        case 1: .one(entry: entries[0])
        default: .several(count: entries.count)
        }
    }

    /// Every outcome item `index` can come to, in two folders on this side or on the far side; failing to be
    /// read or written, it names an entry of its own or none.
    private static func outcomes(of index: Int) -> [ItemTally.Outcome] {
        [
            .landed(folder: "/a"), .landed(folder: "/b"), .landed(folder: nil),
            .failed(.refused, folder: "/a", promised: false), .failed(.refused, folder: "/a", promised: true),
            .failed(.refused, folder: "/b", promised: false),
            .failed(.unreadable(entry: ItemEntry(["item\(index)", "x"])), folder: nil, promised: false),
            .failed(.unreadable(entry: nil), folder: "/b", promised: false),
            .failed(.unwritable(entry: ItemEntry(["item\(index)", "y"])), folder: "/b", promised: false),
            .failed(.unwritable(entry: nil), folder: "/a", promised: false),
            .failed(.unsupplied, folder: "/a", promised: true), .failed(.failed, folder: "/a", promised: false),
        ]
    }

    /// Three items reach one folder holding a landed and a refused item while
    /// another folder's counts change; two items reach every replacement of
    /// an outcome by a second and a third.
    @Test(
        "every sequence of up to `depth` ends of `items` items keeps the account counted from scratch",
        arguments: [(items: 2, depth: 4), (items: 3, depth: 3)])
    func incrementalMatchesScratch(items: Int, depth: Int) {
        let events = (0..<items).flatMap { index in Self.outcomes(of: index).map { (index, $0) } }
        var sequences: [[(Int, ItemTally.Outcome)]] = [[]]
        for _ in 0..<depth {
            sequences = sequences.flatMap { sequence in events.map { sequence + [$0] } }
            for sequence in sequences {
                var tally = ItemTally()
                var last: [Int: ItemTally.Outcome] = [:]
                for (index, outcome) in sequence {
                    tally.record(outcome, at: index)
                    last[index] = outcome
                }
                let anyFailed = last.values.contains { if case .failed = $0 { true } else { false } }
                guard tally.account(items: items) == Self.account(of: last, items: items), tally.outcomes == last,
                    tally.ended == last.count, tally.hasFailures == anyFailed
                else {
                    Issue.record("the tally diverged after \(sequence)")
                    return
                }
            }
        }
    }
}
