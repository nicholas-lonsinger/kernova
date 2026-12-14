import AppKit
import KernovaAppKitShared
import KernovaCore
import KernovaKit
import KernovaTransferProgress

/// The banner over a VM's display, in the window's top-right corner, that shows
/// the VM's transfers while the window is in full screen — where the menu bar
/// and the Transfers toolbar item are hidden.
///
/// It renders the report the Transfers item and its popover read, through the
/// same list: one transfer as its own readout, several as one summary row that
/// opens the popover's list, a standing refusal with its Clear. It is shown
/// only in full screen and only while the report has something to list.
@MainActor
final class VMDisplayTransferBanner {
    /// Clears the guest's menu bar, as a notification banner does the Mac's.
    private static let topInset: CGFloat = 40
    private static let trailingInset: CGFloat = 16
    private static let cornerRadius: CGFloat = 12

    private let instance: VMInstance
    private let list: VMTransfersViewController
    private let popover = VMTransfersPopover()
    private let banner = NSVisualEffectView()
    private var observation: ObservationLoop?

    /// Whether the window is in full screen, as its delegate reported.
    private var isFullScreen = false

    /// Puts the banner over `host`, hidden, and starts following `instance`.
    init(instance: VMInstance, over host: NSView) {
        self.instance = instance
        self.list = VMTransfersViewController(instance: instance)

        banner.material = .hudWindow
        banner.blendingMode = .withinWindow
        banner.state = .active
        banner.appearance = NSAppearance(named: .darkAqua)
        banner.wantsLayer = true
        banner.layer?.cornerRadius = Self.cornerRadius
        banner.layer?.masksToBounds = true
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.isHidden = true
        banner.setAccessibilityElement(true)
        banner.setAccessibilityRole(.group)

        list.loadViewIfNeeded()
        let content = list.view
        content.translatesAutoresizingMaskIntoConstraints = false
        banner.addSubview(content)
        host.addSubview(banner)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: banner.topAnchor),
            content.bottomAnchor.constraint(equalTo: banner.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: banner.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: banner.trailingAnchor),
            banner.topAnchor.constraint(equalTo: host.topAnchor, constant: Self.topInset),
            banner.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -Self.trailingInset),
        ])

        observation = observeRecurring(
            track: { [weak self] in
                _ = self?.instance.clipboardTransferReport
                _ = self?.instance.name
            },
            apply: { [weak self] in self?.refresh() })
    }

    /// Follows the window's full-screen state, which its delegate reports.
    func setFullScreen(_ fullScreen: Bool) {
        isFullScreen = fullScreen
        refresh()
    }

    /// Stops following the VM and puts the banner away, for a window that is closing.
    func stop() {
        observation?.cancel()
        observation = nil
        popover.close()
        banner.isHidden = true
    }

    private func refresh() {
        let report = instance.clipboardTransferReport
        guard isFullScreen, report != .idle else {
            popover.close()
            banner.isHidden = true
            return
        }
        list.show(report, vmName: instance.name, summarized: true) { [weak self] in self?.openList() }
        banner.setAccessibilityLabel(Self.label(for: report, vmName: instance.name))
        banner.isHidden = false
        popover.refresh(for: instance)
    }

    /// Opens the Transfers popover's list from the banner.
    private func openList() {
        popover.toggle(for: instance) { [banner] presenter, content in
            presenter.show(content: content, from: banner, preferredEdge: .minY)
        }
    }

    /// What VoiceOver reads of the banner: the one transfer's summary, the count and progress of several, or
    /// the refusal's notice.
    private static func label(for report: ClipboardTransferReport, vmName: String) -> String {
        let readouts = report.readouts
        let transfers =
            readouts.count > 1
            ? ClipboardProgressFormat.groupSummary(count: readouts.count, fraction: report.combinedFraction)
            : readouts.first.map { ClipboardProgressFormat.summary($0, pendingBehind: 0) }
        let refusal = report.refusal.map {
            let wording = ClipboardTransferWording.wording(for: $0, vmName: vmName)
            return "\(wording.headline) \(wording.message)"
        }
        return [transfers, refusal].compactMap(\.self).joined(separator: ". ")
    }
}
