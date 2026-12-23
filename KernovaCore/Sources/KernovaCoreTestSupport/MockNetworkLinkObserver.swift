@testable import KernovaCore

/// Stand-in for `NetworkLinkObserving`: a link change fires when a test
/// delivers one.
@MainActor
final class MockNetworkLinkObserver: NetworkLinkObserving {
    private var onChange: (@MainActor () -> Void)?

    func start(onChange: @escaping @MainActor () -> Void) { self.onChange = onChange }

    func stop() { onChange = nil }

    func deliverChange() { onChange?() }
}
