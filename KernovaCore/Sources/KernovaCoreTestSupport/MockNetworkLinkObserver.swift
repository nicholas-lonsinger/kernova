@testable import KernovaCore

/// Stand-in for `NetworkLinkObserving` whose link changes the test posts.
@MainActor
final class MockNetworkLinkObserver: NetworkLinkObserving {
    private var onChange: (@MainActor () -> Void)?

    func start(onChange: @escaping @MainActor () -> Void) { self.onChange = onChange }

    func stop() { onChange = nil }

    /// Delivers one host link change, as the dynamic store does.
    func postChange() { onChange?() }
}
