import AppKit
import KernovaAgentHost
import KernovaAppKitShared
import KernovaCommandModel
import KernovaCore

/// Trailing accessory shown in the sidebar row when the guest agent needs
/// the user's attention.
///
/// An `NSButton` showing an SF Symbol per status, at fixed size. Click opens
/// an `NSPopover` hosting an ``GuestAgentStatusViewController``.
@MainActor
final class SidebarAgentStatusButtonView: NSView {
    /// Invoked when the user activates the popover's guest-agent disk control.
    var onDiskControl: (() -> Void)?

    /// Invoked when the user activates the popover's "Don't show again" link.
    var onDismiss: (() -> Void)?

    /// The accessory's fixed square dimension — also read by the sidebar
    /// snap-to-fit measurement, so it reserves the right trailing width.
    static let width: CGFloat = 16

    private let iconButton = NSButton()
    private let popoverPresenter = PopoverPresenter()
    private let contentVC = GuestAgentStatusViewController()

    private(set) var presentation = GuestAgentPresentation(hub: .empty)
    var status: AgentStatus { presentation.status }
    private(set) var diskControl: GuestAgentDiskControl.Model?
    private(set) var hasDismissAction: Bool = false

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        configureIconButton()
        contentVC.onDiskControl = { [weak self] in
            guard let self else { return }
            onDiskControl?()
            popoverPresenter.close()
        }
        contentVC.onDone = { [weak self] in self?.popoverPresenter.close() }
        contentVC.onDismiss = { [weak self] in
            guard let self else { return }
            onDismiss?()
            popoverPresenter.close()
        }

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.width),
            heightAnchor.constraint(equalToConstant: Self.width),
            iconButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            iconButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            iconButton.topAnchor.constraint(equalTo: topAnchor),
            iconButton.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SidebarAgentStatusButtonView does not support NSCoder")
    }

    /// Applies a new presentation / disk control / dismiss-availability
    /// snapshot.
    ///
    /// An open popover is updated in place, so an in-flight change doesn't
    /// dismiss it.
    func configure(
        presentation: GuestAgentPresentation, diskControl: GuestAgentDiskControl.Model, hasDismissAction: Bool
    ) {
        self.presentation = presentation
        self.diskControl = diskControl
        self.hasDismissAction = hasDismissAction

        toolTip = Self.helpText(for: status)
        applyVisualState()

        contentVC.update(presentation: presentation, diskControl: diskControl, hasDismissAction: hasDismissAction)
    }

    /// Closes any open popover.
    ///
    /// Called when the cell is recycled, rebound, or hidden, so a stale popover
    /// can't fire its action against the wrong VM.
    func reset() {
        popoverPresenter.close()
    }

    // MARK: - Subview configuration

    private func configureIconButton() {
        iconButton.translatesAutoresizingMaskIntoConstraints = false
        iconButton.bezelStyle = .accessoryBarAction
        iconButton.isBordered = false
        iconButton.imageScaling = .scaleProportionallyDown
        iconButton.target = self
        iconButton.action = #selector(iconTapped(_:))
        addSubview(iconButton)
    }

    private func applyVisualState() {
        iconButton.image = .systemSymbol(
            Self.symbolName(for: status), accessibilityDescription: Self.helpText(for: status)
        )
        iconButton.contentTintColor = Self.symbolColor(for: status)
    }

    // MARK: - Actions

    @objc private func iconTapped(_: NSButton) {
        if popoverPresenter.isShown {
            popoverPresenter.close()
        } else {
            popoverPresenter.show(content: contentVC, from: self, preferredEdge: .maxX)
        }
    }

    // MARK: - Per-status visual mapping

    static func symbolName(for status: AgentStatus) -> String {
        switch status {
        case .waiting, .agent(.disconnected): "exclamationmark.circle.fill"
        case .agent(.outdated): "arrow.triangle.2.circlepath.circle.fill"
        case .agent(.updating): "arrow.triangle.2.circlepath.circle.fill"
        case .agent(.current), .agent(.connected): "checkmark.circle.fill"
        case .agent(.unresponsive): "wifi.exclamationmark"
        case .agent(.reinstallNeeded): "exclamationmark.triangle.fill"
        }
    }

    static func symbolColor(for status: AgentStatus) -> NSColor {
        switch status {
        case .waiting, .agent(.disconnected): StatusColor.inactive
        case .agent(.outdated): StatusColor.warning
        case .agent(.updating): StatusColor.inactive
        case .agent(.current), .agent(.connected): StatusColor.running
        case .agent(.unresponsive): StatusColor.warning
        case .agent(.reinstallNeeded): StatusColor.warning
        }
    }

    /// The badge's tooltip and accessibility description: the status's
    /// ``VMAgentStatus/title``, then the versions it carries.
    static func helpText(for status: AgentStatus) -> String {
        let versions: String? =
            switch status {
            case .waiting: nil
            case .agent(.outdated(let installed, let bundled)), .agent(.reinstallNeeded(let installed, let bundled, _)),
                .agent(.updating(let installed, let bundled)):
                "\(installed) → \(bundled)"
            case .agent(.disconnected(let last)): last.isEmpty ? nil : "was \(last)"
            case .agent(.current(let version)), .agent(.connected(let version)), .agent(.unresponsive(let version)):
                version
            }
        return status.kind.title + (versions.map { " (\($0))" } ?? "")
    }
}
