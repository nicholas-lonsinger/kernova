import AppKit
import KernovaAppKitShared
import KernovaCore
import KernovaKit
import KernovaTransferProgress

/// The banner over a VM's display, in its top-right corner, that lists the VM's
/// transfers while the window hosting the display is in full screen — where the
/// menu bar and the Transfers toolbar item are hidden.
///
/// It shows what the Transfers popover shows, from the same report through the
/// same list: every transfer with its Cancel, then a standing refusal with its
/// Clear. It is shown only in full screen and only while the report has
/// something to list, in whichever window the display view is in.
@MainActor
final class VMDisplayTransferBanner: NSVisualEffectView {
    /// Clears the guest's menu bar, as a notification banner does the Mac's.
    private static let topInset: CGFloat = 40
    private static let trailingInset: CGFloat = 16
    private static let cornerRadius: CGFloat = 12

    private let instance: VMInstance
    private let list: VMTransfersViewController
    private var observation: ObservationLoop?

    /// Whether the window this banner is in is in full screen.
    private var isFullScreen = false

    /// A banner for `instance`, hidden until its window is in full screen with a transfer to list.
    init(instance: VMInstance) {
        self.instance = instance
        self.list = VMTransfersViewController(instance: instance)
        super.init(frame: .zero)

        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = Self.cornerRadius
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)

        list.loadViewIfNeeded()
        let content = list.view
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        observation = observeRecurring(
            track: { [weak self] in
                _ = self?.instance.clipboardTransferReport
                _ = self?.instance.name
            },
            apply: { [weak self] in self?.refresh() })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("VMDisplayTransferBanner does not support NSCoder")
    }

    /// Pins the banner to `host`'s top-right corner.
    func install(over host: NSView) {
        host.addSubview(self)
        NSLayoutConstraint.activate([
            topAnchor.constraint(equalTo: host.topAnchor, constant: Self.topInset),
            trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -Self.trailingInset),
        ])
    }

    // MARK: - Full screen

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window { NotificationCenter.default.removeObserver(self, name: nil, object: window) }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return setFullScreen(false) }
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(windowDidEnterFullScreen),
            name: NSWindow.didEnterFullScreenNotification, object: window)
        center.addObserver(
            self, selector: #selector(windowWillExitFullScreen),
            name: NSWindow.willExitFullScreenNotification, object: window)
        setFullScreen(window.styleMask.contains(.fullScreen))
    }

    @objc private func windowDidEnterFullScreen(_ notification: Notification) { setFullScreen(true) }
    @objc private func windowWillExitFullScreen(_ notification: Notification) { setFullScreen(false) }

    private func setFullScreen(_ fullScreen: Bool) {
        isFullScreen = fullScreen
        refresh()
    }

    // MARK: - Content

    private func refresh() {
        let report = instance.clipboardTransferReport
        guard isFullScreen, report != .idle else {
            isHidden = true
            return
        }
        list.show(report, vmName: instance.name)
        setAccessibilityLabel(Self.label(for: report, vmName: instance.name))
        isHidden = false
    }

    /// What VoiceOver reads of the banner: each listed transfer's summary, then the refusal's notice.
    private static func label(for report: ClipboardTransferReport, vmName: String) -> String {
        let transfers = report.readouts.map { ClipboardProgressFormat.summary($0, pendingBehind: 0) }
        let refusal = report.refusal.map {
            let wording = ClipboardTransferWording.wording(for: $0, vmName: vmName)
            return "\(wording.headline) \(wording.message)"
        }
        return (transfers + [refusal].compactMap(\.self)).joined(separator: ". ")
    }
}
