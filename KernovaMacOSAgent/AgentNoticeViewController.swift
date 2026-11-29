import AppKit
import KernovaAppKitShared

/// Content for the callout the status item shows when a transfer this guest
/// took part in ends in a refusal: the dropdown's own line for it.
@MainActor
final class AgentNoticeViewController: NSViewController {
    private let line: String

    init(line: String) {
        self.line = line
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("AgentNoticeViewController does not support NSCoder")
    }

    override func loadView() {
        installCalloutStack(rows: [makeCalloutBody(line, color: .labelColor)])
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        syncCalloutContentSize()
    }
}
