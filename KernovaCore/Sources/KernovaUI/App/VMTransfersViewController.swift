import AppKit
import KernovaAppKitShared
import KernovaCore
import KernovaKit
import KernovaLogging
import KernovaTransferProgress

/// The Transfers toolbar item's popover: a row for each entry of one VM's
/// transfer report — each transfer, running with its Cancel or ended within the
/// dwell, in the report's readout order so a row keeps its place until it goes,
/// then the refusal that stands with its Clear — updated in place as the report
/// changes.
///
/// Shown in the display window's full-screen banner too, where a report of
/// several transfers is ``show(_:vmName:summarized:)`` as one summary row.
@MainActor
final class VMTransfersViewController: NSViewController {
    /// Cancels the operation a row's readout was rendered for.
    private let onCancel: (ClipboardTransferOperationID) -> Void
    /// Dismisses the refusal a row was rendered for.
    private let onClear: (ClipboardTransferRefusal) -> Void

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "VMTransfersViewController")

    private let rows = NSStackView()
    /// The summary row of several transfers, once one has been shown.
    private let summaryRow = TransfersSummaryRow()
    /// The readout rows on screen, by the operation each shows, so an update
    /// moves a row's bar rather than starting a new one.
    private var readouts: [ClipboardTransferOperationID: ClipboardProgressReadoutView] = [:]
    /// The standing refusal's row, while one stands.
    private var refusalRow: TransferRefusalRow?
    /// The rules between rows, reused as rows come and go.
    private var separators: [NSBox] = []

    init(
        onCancel: @escaping (ClipboardTransferOperationID) -> Void,
        onClear: @escaping (ClipboardTransferRefusal) -> Void
    ) {
        self.onCancel = onCancel
        self.onClear = onClear
        super.init(nibName: nil, bundle: nil)
    }

    /// A list whose Cancel and Clear act on `instance`'s transfers.
    convenience init(instance: VMInstance) {
        self.init(
            onCancel: { [weak instance] id in
                guard let instance, !AppClipboardReadout.cancel(id, in: [instance]) else { return }
                Self.logger.log(.notice, "Cancel found no live transfer for the row it was shown on")
            },
            onClear: { [weak instance] refusal in instance?.dismissClipboardRefusal(refusal) })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("VMTransfersViewController does not support NSCoder")
    }

    override func loadView() {
        rows.orientation = .vertical
        rows.alignment = .centerX
        rows.spacing = 0
        rows.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(rows)
        NSLayoutConstraint.activate([
            rows.topAnchor.constraint(equalTo: container.topAnchor),
            rows.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            rows.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            container.widthAnchor.constraint(equalToConstant: CalloutStyle.width),
        ])
        container.setAccessibilityElement(true)
        container.setAccessibilityRole(.group)
        container.setAccessibilityLabel("Transfers")
        view = container
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        syncContentSize()
    }

    /// Publishes the rows' size as `preferredContentSize`, which the popover follows.
    ///
    /// The rows are measured, not the root view: AppKit holds a view controller's view
    /// to its `preferredContentSize` with a priority-501 height constraint, which
    /// outranks the fitting compression, so the root's `fittingSize` never drops below
    /// the size last published and a popover would only ever grow.
    private func syncContentSize() {
        let size = NSSize(width: CalloutStyle.width, height: rows.fittingSize.height)
        guard preferredContentSize != size else { return }
        preferredContentSize = size
    }

    /// Shows the entries of `report`, the report of the VM named `vmName`: with `summarized`, one row summing up
    /// its transfers where there are several, which `onSummaryTap` answers a click on.
    func show(
        _ report: ClipboardTransferReport, vmName: String, summarized: Bool = false,
        onSummaryTap: (() -> Void)? = nil
    ) {
        loadViewIfNeeded()
        var shown: [NSView] = []
        var kept: Set<ClipboardTransferOperationID> = []
        func addReadout(_ readout: ClipboardTransferReadout) {
            let id = readout.snapshot.operationID
            let row = readouts[id] ?? ClipboardProgressReadoutView(surface: .listRow)
            readouts[id] = row
            kept.insert(id)
            row.apply(readout, pendingBehind: 0)
            let cancellable = if case .running(let snapshot) = readout { snapshot.isCancellable } else { false }
            row.onCancel = cancellable ? { [weak self] in self?.onCancel(id) } : nil
            shown.append(row)
        }

        if summarized, report.readouts.count > 1 {
            summaryRow.show(count: report.readouts.count, fraction: report.combinedFraction, onTap: onSummaryTap)
            shown.append(summaryRow)
        } else {
            for readout in report.readouts { addReadout(readout) }
        }
        if let refusal = report.refusal {
            let row = refusalRow ?? TransferRefusalRow()
            row.show(
                ClipboardTransferWording.wording(for: refusal, vmName: vmName),
                onClear: { [weak self] in self?.onClear(refusal) })
            refusalRow = row
            shown.append(row)
        } else {
            refusalRow = nil
        }
        readouts = readouts.filter { kept.contains($0.key) }

        var arranged: [NSView] = []
        for (index, row) in shown.enumerated() {
            if index > 0 { arranged.append(separator(index - 1)) }
            arranged.append(row)
        }
        // Rearranged only when the rows change, not at every progress update.
        if !rows.views(in: .top).elementsEqual(arranged, by: ===) {
            rows.setViews(arranged, in: .top)
        }
        // Sized with every change of rows, and at layout, so a popover about to open
        // takes the rows' size.
        syncContentSize()
    }

    /// The `index`th rule between rows.
    private func separator(_ index: Int) -> NSBox {
        while separators.count <= index {
            let rule = NSBox()
            rule.boxType = .separator
            rule.translatesAutoresizingMaskIntoConstraints = false
            rule.widthAnchor.constraint(equalToConstant: CalloutStyle.bodyWidth).isActive = true
            separators.append(rule)
        }
        return separators[index]
    }
}

/// A refused transfer's row in the Transfers popover: the notice's headline and
/// message, and Clear.
@MainActor
private final class TransferRefusalRow: NSView {
    private static let spacing: CGFloat = 8

    private let headline = TransferRefusalRow.makeLabel(
        font: .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold), color: .labelColor)
    private let message = TransferRefusalRow.makeLabel(
        font: .systemFont(ofSize: NSFont.smallSystemFontSize), color: .secondaryLabelColor)
    private let clearButton = NSButton(title: "Clear", target: nil, action: nil)
    /// Dismisses the refusal the row shows, read at click time.
    private var onClear: (() -> Void)?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        clearButton.bezelStyle = .rounded
        clearButton.controlSize = .small
        clearButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        clearButton.target = self
        clearButton.action = #selector(clearTapped)
        clearButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        clearButton.setContentHuggingPriority(.required, for: .horizontal)
        // A wrapping label measures its height at this width.
        headline.preferredMaxLayoutWidth =
            CalloutStyle.bodyWidth - clearButton.fittingSize.width - Self.spacing
        message.preferredMaxLayoutWidth = CalloutStyle.bodyWidth

        let headlineRow = NSStackView(views: [headline, clearButton])
        headlineRow.orientation = .horizontal
        headlineRow.alignment = .firstBaseline
        headlineRow.spacing = Self.spacing

        let stack = NSStackView(views: [headlineRow, message])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: CalloutStyle.width),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: CalloutStyle.verticalSpacing),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -CalloutStyle.verticalSpacing),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: CalloutStyle.padding),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -CalloutStyle.padding),
            headlineRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        // One element for VoiceOver, labelled with the whole notice, Clear inside it.
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("TransferRefusalRow does not support NSCoder")
    }

    /// Shows `wording`, with `onClear` behind Clear.
    func show(_ wording: ClipboardTransferWording, onClear: @escaping () -> Void) {
        headline.stringValue = wording.headline
        message.stringValue = wording.message
        self.onClear = onClear
        setAccessibilityLabel("\(wording.headline) \(wording.message)")
    }

    @objc private func clearTapped() {
        onClear?()
    }

    private static func makeLabel(font: NSFont, color: NSColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        // `NSTextField(wrappingLabelWithString:)` is selectable by default.
        label.isSelectable = false
        return label
    }
}

/// One row summing up several transfers: how many, and their progress together.
@MainActor
private final class TransfersSummaryRow: NSView {
    private let headline = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private var onTap: (() -> Void)?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        headline.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        headline.textColor = .labelColor
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        bar.style = .bar
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.controlSize = .small

        let stack = NSStackView(views: [headline, bar, detail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: CalloutStyle.width),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: CalloutStyle.verticalSpacing),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -CalloutStyle.verticalSpacing),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: CalloutStyle.padding),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -CalloutStyle.padding),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(tapped)))

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("TransfersSummaryRow does not support NSCoder")
    }

    func show(count: Int, fraction: Double, onTap: (() -> Void)?) {
        headline.stringValue = ClipboardProgressFormat.groupHeadline(count: count)
        detail.stringValue = ClipboardProgressFormat.percent(fraction: fraction)
        bar.doubleValue = fraction
        self.onTap = onTap
        setAccessibilityLabel(ClipboardProgressFormat.groupSummary(count: count, fraction: fraction))
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    @objc private func tapped() {
        onTap?()
    }
}

/// The Transfers popover of one anchor — a toolbar item or a banner — showing
/// the list for the VM it was opened for and following its report until the
/// report has nothing left to list.
@MainActor
final class VMTransfersPopover {
    private let presenter = PopoverPresenter()
    private var content: VMTransfersViewController?

    init() {
        presenter.onClose = { [weak self] in
            guard let self, !self.presenter.isShown else { return }
            self.content = nil
        }
    }

    var isShown: Bool { presenter.isShown }

    func close() { presenter.close() }

    /// Brings the popover up for `instance`, or closes it when it is up, through `present`, which shows the
    /// content it is handed from the anchor. Does nothing while `instance`'s report has nothing to list.
    func toggle(
        for instance: VMInstance, present: (PopoverPresenter, VMTransfersViewController) -> Void
    ) {
        if presenter.isShown {
            presenter.close()
            return
        }
        guard instance.clipboardTransferReport != .idle else { return }
        let content = VMTransfersViewController(instance: instance)
        content.show(instance.clipboardTransferReport, vmName: instance.name)
        self.content = content
        present(presenter, content)
    }

    /// Updates the popover to `instance`'s report, closing it when `instance` is gone or has nothing to list.
    func refresh(for instance: VMInstance?) {
        guard presenter.isShown else { return }
        if let instance, instance.clipboardTransferReport != .idle {
            content?.show(instance.clipboardTransferReport, vmName: instance.name)
        } else {
            presenter.close()
        }
    }
}
