import AppKit
import KernovaCommandModel
import KernovaCore

/// Leaf-row cell for a bundle on its way to becoming a VM's row — an arrival
/// still writing its bundle, or a bundle whose read has not landed, in the
/// VMs directory or an import's source: a spinner in the icon slot, the name,
/// the detail line Show Details adds, and as the tooltip an arrival's status
/// line, which follows its stage (Cancelling), or what a pending read waits on.
@MainActor
final class SidebarArrivalRowCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("SidebarArrivalRowCell")

    /// Reads the row's tooltip, live.
    private var liveToolTip: (() -> String?)?
    /// Reads the row's detail line, live, `nil` when rows show none.
    private var detail: (() -> String?)?
    private var observation: ObservationLoop?

    private let spinner = NSProgressIndicator()
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.reuseIdentifier
        buildLayout()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SidebarArrivalRowCellView does not support NSCoder")
    }

    private func buildLayout() {
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.setContentHuggingPriority(.required, for: .horizontal)

        nameLabel.font = Typography.body
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Set like ``SidebarVMRowCellView``'s detail line.
        detailLabel.font = SidebarVMRowCellView.detailFont
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.isHidden = true

        let nameColumn = NSStackView(views: [nameLabel, detailLabel])
        nameColumn.orientation = .vertical
        nameColumn.alignment = .leading
        nameColumn.spacing = 0

        let row = NSStackView(views: [spinner, nameColumn])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = Spacing.small
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        textField = nameLabel

        // The same insets and icon slot as ``SidebarVMRowCellView``, so the name
        // does not shift when the row becomes its VM's.
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 20),
        ])
    }

    func configure(arrival: VMArrival, detail: @escaping () -> String?) {
        configure(name: arrival.name, toolTip: { [weak arrival] in arrival?.statePresentation.text }, detail: detail)
    }

    func configure(pending bundle: PendingBundle, detail: @escaping () -> String?) {
        configure(name: bundle.name, toolTip: { PendingBundle.toolTip }, detail: detail)
    }

    func configure(pendingImport pending: PendingImport, detail: @escaping () -> String?) {
        configure(name: pending.name, toolTip: { PendingImport.toolTip }, detail: detail)
    }

    private func configure(name: String, toolTip: @escaping () -> String?, detail: @escaping () -> String?) {
        liveToolTip = toolTip
        self.detail = detail
        nameLabel.stringValue = name
        spinner.startAnimation(nil)
        applyLiveState()
        observation?.cancel()
        observation = observeRecurring(
            track: { [weak self] in
                _ = self?.liveToolTip?()
                _ = self?.detail?()
            },
            apply: { [weak self] in self?.applyLiveState() })
    }

    private func applyLiveState() {
        toolTip = liveToolTip?()
        let detailText = detail?()
        detailLabel.stringValue = detailText ?? ""
        detailLabel.isHidden = detailText == nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        observation?.cancel()
        observation = nil
        liveToolTip = nil
        detail = nil
        detailLabel.isHidden = true
        spinner.stopAnimation(nil)
        toolTip = nil
    }
}
