import Foundation

/// The app's first listing of the library, awaited once however many front
/// doors ask.
///
/// Every automation front door faces the same race: a request can be delivered
/// while the launch is still listing the VMs directory, and a verb run against
/// a library not listed yet refuses with "no virtual machine named…". One
/// instance is shared by every door, so a burst of requests — however many
/// doors they arrive through — parks on a single task.
///
/// The listing gives every bundle a row without reading it, so it waits on
/// no bundle: a request waits itself on the reads under way that can change
/// its answer (``VMCommandCore/awaitReads(changing:)``).
@MainActor
package final class LibraryReadiness {
    /// The single await, started with the instance so the landing is on record
    /// whether or not a door has asked yet.
    private let landing: Task<Void, Never>

    /// Whether the listing is taken — what a door that cannot suspend reads.
    package private(set) var hasLanded = false

    package init(awaitReady: @escaping @Sendable () async -> Void) {
        landing = Task { await awaitReady() }
        Task { [weak self] in await self?.ready() }
    }

    /// Returns once the app's first listing of the library is taken.
    package func ready() async {
        await landing.value
        hasLanded = true
    }
}
