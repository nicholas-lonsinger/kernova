import AppKit
import KernovaCommandModel
import KernovaCore
import KernovaKit
import KernovaLogging
import UniformTypeIdentifiers

/// Pure-AppKit sidebar: a source-list `NSOutlineView` listing virtual machines
/// under collapsible sections — the smart groups, the folders and "Virtual
/// Machines", in the order the user arranges them.
///
/// The outline view's items are the nodes of a ``SidebarTree`` built from
/// ``SidebarLayout/project(entries:options:search:retaining:organization:context:)``,
/// updated by inserts and removes; per-row live updates are owned by each
/// ``SidebarVMRowCellView``. Selection is a two-way binding to
/// `viewModel.selection`, idempotent in both directions.
@MainActor
final class SidebarViewController: NSViewController {
    static let logger = KernovaLogger(subsystem: "app.kernova", category: "SidebarViewController")

    let viewModel: VMLibraryViewModel
    /// What a detail line stated relative to the present reads it from.
    private let clock: MinuteClock
    private var preferences: AppPreferences { viewModel.preferences }
    let outlineView = SidebarOutlineView()
    /// Writes and shows the library's ``VMLibrary/sidebarSearch``.
    let searchField = NSSearchField()
    /// Whether ``searchField`` is on screen. A hidden field holds no search, so
    /// the list it would narrow is never narrowed out of sight.
    private(set) var isSearchShown = false
    /// The search text the field and the library last agreed on: what the
    /// field last sent, or the last outside write shown in it.
    ///
    /// The field is written only when the library's text differs from this,
    /// never by comparing against the field: `NSSearchField` sends its action
    /// after a typing delay, and not at all while marked text is composing, so
    /// the field routinely holds text the library has not seen yet.
    private var agreedSearchText = ""
    private let scrollView = NSScrollView()
    private lazy var scrollTopBelowSearch = scrollView.topAnchor.constraint(
        equalTo: searchField.bottomAnchor, constant: 6)
    private lazy var scrollTopAtEdge = scrollView.topAnchor.constraint(equalTo: view.topAnchor)
    let tree = SidebarTree()

    private var modelObservation: ObservationLoop?

    /// The VM row or section header currently hosting an inline-rename field
    /// editor, so the rename loop doesn't restart an in-flight edit.
    private var editingNode: SidebarNode?

    /// The text the next rename the rename pass opens holds in place of the
    /// name: what a refused rename was committed with.
    private var renameDraft: String?

    /// Builds each section header's menu and a row's folder and tag items; a
    /// pick runs its command.
    lazy var viewMenu = SidebarViewMenu(viewModel: viewModel) { [weak self] command in self?.perform(command) }

    private static let groupCellID = NSUserInterfaceItemIdentifier("SidebarGroupHeaderCell")
    private static let placeholderCellID = NSUserInterfaceItemIdentifier("SidebarPlaceholderCell")
    private static let mainColumnID = NSUserInterfaceItemIdentifier("main")
    private static let leafRowHeight: CGFloat = 42
    private static let groupRowHeight: CGFloat = 24

    // MARK: - Init

    init(viewModel: VMLibraryViewModel, clock: MinuteClock = .wall) {
        self.viewModel = viewModel
        self.clock = clock
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("SidebarViewController does not support NSCoder")
    }

    // MARK: - Lifecycle

    override func loadView() {
        let container = NSView()

        let column = NSTableColumn(identifier: Self.mainColumnID)
        column.resizingMask = .autoresizingMask
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.style = .sourceList
        outlineView.indentationPerLevel = 4
        outlineView.floatsGroupRows = false
        outlineView.allowsColumnReordering = false
        outlineView.allowsColumnResizing = false
        outlineView.allowsMultipleSelection = false
        outlineView.allowsEmptySelection = true
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.target = self
        outlineView.doubleAction = #selector(rowDoubleClicked(_:))
        outlineView.renameClicks.begin = { [weak self] row in
            guard let self,
                let instance = (self.outlineView.item(atRow: row) as? SidebarRow)?.entry.vm,
                self.viewModel.capabilities.isAvailable(.rename, on: instance)
            else { return }
            self.viewModel.renameVMInSidebar(instance)
        }
        outlineView.registerForDraggedTypes([
            Self.rowPasteboardType,
            Self.sectionPasteboardType,
            .fileURL,
            NSPasteboard.PasteboardType(UTType.kernovaVM.identifier),
        ])
        // A row moves within its own list and is copied into a folder.
        outlineView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        outlineView.contextMenuForRow = { [weak self] row in
            self?.contextMenu(forRow: row)
        }

        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        // Overlay whatever the scroll-bar setting: the divider snap fits the
        // outline to the longest name (`widthToFitLongestRow()`), and a legacy
        // scroller, shown only while the list overflows, takes its gutter out of
        // that width whenever it appears, truncating the name the snap fitted.
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        // Leave `automaticallyAdjustsContentInsets` at its default (true): in a
        // full-size-content window with a unified toolbar, it insets the outline
        // content below the toolbar instead of letting rows scroll under it.
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        searchField.placeholderString = "Search"
        searchField.setAccessibilityLabel("Search virtual machines by name")
        agreedSearchText = viewModel.library.sidebarSearch.text
        searchField.stringValue = agreedSearchText
        searchField.target = self
        searchField.action = #selector(searchFieldChanged(_:))
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(searchField)
        container.addSubview(scrollView)
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 8),
            searchField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        view = container
        isSearchShown = !agreedSearchText.isEmpty
        applySearchLayout()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let changes = tree.update(to: viewModel.sidebarLayout)
        outlineView.reloadData()
        expandCreated(changes.created)
    }

    /// Opens each created section as last saved; a group header lists its rows
    /// beside it and opens nothing.
    private func expandCreated(_ nodes: [SidebarNode]) {
        for case let section as SidebarSection in nodes {
            applySavedExpansion(to: section)
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if modelObservation == nil {
            modelObservation = observeRecurring(
                track: { [weak self] in
                    guard let self else { return }
                    // Everything `sync()` reads from the model. Computing the
                    // layout reads exactly what it depends on: the entries,
                    // the options, and each value the active filter, sort and
                    // grouping read of every VM.
                    _ = self.viewModel.sidebarLayout
                    _ = self.viewModel.selection
                    _ = self.viewModel.isRevealPending
                    _ = self.viewModel.activeRename
                    _ = self.viewModel.library.sidebarSearch
                },
                apply: { [weak self] in self?.sync() }
            )
        }
        // Everything the observation watches can change while it is torn down,
        // and re-arming it fires nothing — a `withObservationTracking`
        // registration only reports changes made *after* it.
        sync()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        modelObservation?.cancel()
        modelObservation = nil
        outlineView.renameClicks.cancel()
    }

    // MARK: - Model → view

    /// Brings the outline view to the model: the projection first, so the
    /// selection and the rename resolve against the tree that lists the
    /// library's current entries.
    ///
    /// The one entry point to the selection and rename passes. Every step is
    /// idempotent, so a pass the outline view's own callbacks start in the
    /// middle of another changes nothing the outer pass then undoes.
    private func sync() {
        applyOutsideSearch()
        applyProjection()
        applySelectionFromModel(takingReveal: true)
        applyRenameState()
    }

    /// Brings the tree to the library's current projection and applies the
    /// change as inserts, removes and per-row reloads, so a row the change
    /// leaves alone keeps its view — and any rename open in it.
    ///
    /// The model's selection then moves onto the new rows
    /// (``VMLibrary/reconcileSelection(with:)``): a selected VM the change hid
    /// from its section and the library is no longer selected, and a sidebar
    /// rename of it ends.
    private func applyProjection() {
        let layout = viewModel.sidebarLayout
        let changes = tree.update(to: layout)
        defer {
            viewModel.reconcileSelection(with: layout)
            refreshSectionHeaders()
        }
        guard !changes.isEmpty else { return }
        // Commit a rename whose row the change takes down before the update,
        // through the label's own commit path (resigning first responder).
        // AppKit also ends the edit when it removes the view (observed macOS
        // 27.0), but nothing documents that, and it would run the commit inside
        // the update. The session ends with its view, so a row the change
        // reinserts comes back closed.
        if let editingNode, changes.detaches(editingNode) {
            view.window?.makeFirstResponder(outlineView)
            self.editingNode = nil
        }
        outlineView.beginUpdates()
        // Each parent's removals index its previous children, its moves the
        // children as each finds them, and its insertions its current ones,
        // which is the order NSOutlineView takes them in; parents' offsets are
        // independent of each other.
        for change in changes.children {
            if !change.removed.isEmpty {
                outlineView.removeItems(at: change.removed, inParent: change.parent, withAnimation: [])
            }
            for move in change.moves {
                outlineView.moveItem(at: move.from, inParent: change.parent, to: move.to, inParent: change.parent)
            }
            if !change.inserted.isEmpty {
                outlineView.insertItems(at: change.inserted, inParent: change.parent, withAnimation: [])
            }
        }
        outlineView.endUpdates()
        for node in changes.reloaded { outlineView.reloadItem(node) }
        expandCreated(changes.created)
    }

    /// Selects the row the model's selection lands on, and moves the model's
    /// selection onto that row when it landed by fallback.
    ///
    /// Only a reveal the library still owes the row
    /// (``VMLibrary/isRevealPending``) opens the collapsed sections hiding
    /// it, and taking it settles it — which only a pass `takingReveal` does,
    /// once every section the pass made has opened, so no section opening
    /// later pushes the revealed row out of view. Any other selection — a
    /// restored one included — leaves the user's collapsed sections as they
    /// are, and the outline shows no selected row while the model keeps the
    /// selection.
    private func applySelectionFromModel(takingReveal: Bool) {
        guard let selection = viewModel.selection, let node = tree.row(resolving: selection) else {
            if outlineView.selectedRow != -1 { outlineView.deselectAll(nil) }
            return
        }
        if node.key != selection { viewModel.selection = node.key }
        let revealing = takingReveal && viewModel.takePendingReveal()
        guard let row = revealing ? revealedRow(of: node) : shownRow(of: node) else {
            if outlineView.selectedRow != -1 { outlineView.deselectAll(nil) }
            return
        }
        let moved = outlineView.selectedRow != row
        if moved {
            outlineView.selectRowIndexes([row], byExtendingSelection: false)
        }
        // NSOutlineView doesn't auto-scroll programmatic selection into view, so a
        // created/cloned/imported VM's row could land off-screen. A pass that
        // leaves the selection where it was scrolls nothing: the view stays
        // where the user, or a section just made, put it.
        if moved || revealing { outlineView.scrollRowToVisible(row) }
    }

    /// Brings the outline view to the model, then scrolls the header of the
    /// section `id` identifies into view — a section just made lands after
    /// every other, where a long library can hide it.
    func scrollSectionIntoView(_ id: SidebarSectionID) {
        sync()
        guard let section = tree.sections.first(where: { $0.id == id }) else { return }
        let row = outlineView.row(forItem: section)
        if row >= 0 { outlineView.scrollRowToVisible(row) }
    }

    /// `node`'s outline row, `nil` while a collapsed ancestor hides it.
    private func shownRow(of node: SidebarNode) -> Int? {
        let row = outlineView.row(forItem: node)
        return row >= 0 ? row : nil
    }

    /// `node`'s outline row, expanding its collapsed ancestors first; `nil` when
    /// the outline view does not list it.
    private func revealedRow(of node: SidebarNode) -> Int? {
        var ancestors: [SidebarNode] = []
        var candidate = node.parent
        while let ancestor = candidate {
            ancestors.append(ancestor)
            candidate = ancestor.parent
        }
        for ancestor in ancestors.reversed() where !outlineView.isItemExpanded(ancestor) {
            outlineView.expandItem(ancestor)
        }
        let row = outlineView.row(forItem: node)
        return row >= 0 ? row : nil
    }

    // MARK: - Search

    @objc private func searchFieldChanged(_ field: NSSearchField) {
        agreedSearchText = field.stringValue
        viewModel.library.sidebarSearch = SidebarNameSearch(text: field.stringValue)
    }

    /// Shows a search the library took from somewhere other than the field —
    /// an App Intent, a reveal clearing it — leaving the field's own pending
    /// edit alone otherwise.
    private func applyOutsideSearch() {
        let text = viewModel.library.sidebarSearch.text
        guard text != agreedSearchText else { return }
        agreedSearchText = text
        searchField.stringValue = text
        if !text.isEmpty { setSearchShown(true) }
    }

    /// Shows the search field and puts the keyboard in it.
    func focusSearchField() {
        setSearchShown(true)
        view.window?.makeFirstResponder(searchField)
    }

    /// Hides the search field, ending its search.
    func hideSearchField() {
        guard isSearchShown else { return }
        // A hidden field can't keep the keyboard; the outline takes it.
        if searchField.currentEditor() != nil { view.window?.makeFirstResponder(outlineView) }
        searchField.stringValue = ""
        agreedSearchText = ""
        viewModel.library.sidebarSearch = SidebarNameSearch()
        setSearchShown(false)
    }

    private func setSearchShown(_ shown: Bool) {
        guard shown != isSearchShown else { return }
        isSearchShown = shown
        applySearchLayout()
    }

    /// Hidden, the field leaves the layout and the outline takes the top edge.
    private func applySearchLayout() {
        searchField.isHidden = !isSearchShown
        NSLayoutConstraint.deactivate([isSearchShown ? scrollTopAtEdge : scrollTopBelowSearch])
        NSLayoutConstraint.activate([isSearchShown ? scrollTopBelowSearch : scrollTopAtEdge])
    }

    // MARK: - Inline rename

    /// The row a sidebar rename of the entry `id` is open in: the row already
    /// editing it while the tree still lists that row, else the row
    /// ``VMLibrary/preferredRow(of:in:)`` resolves to, the row the library's
    /// reconcile keeps the request against.
    private func renameRow(for id: UUID) -> SidebarRow? {
        if let editingRow = editingNode as? SidebarRow, editingRow.key.entryID == id,
            tree.row(for: editingRow.key) === editingRow
        {
            return editingRow
        }
        let row = tree.row(resolving: viewModel.library.preferredRow(of: id))
        return row?.entry.vm == nil ? nil : row
    }

    /// The row or section header `rename` is open in.
    private func renameNode(for rename: SidebarRename) -> SidebarNode? {
        switch rename {
        case .entry(let id): renameRow(for: id)
        case .group(let kind, let id): tree.sections.first { $0.id == SidebarSectionID(kind, id) }
        }
    }

    private func applyRenameState() {
        let draft = renameDraft
        renameDraft = nil
        guard case .sidebar(let rename)? = viewModel.activeRename, let node = renameNode(for: rename) else {
            endActiveEditingIfNeeded()
            return
        }
        guard editingNode !== node else { return }
        // Moving the rename to a different row or header: end the previous
        // session first, committing its in-flight text — the switch path below
        // otherwise never tears the old one down.
        endActiveEditingIfNeeded()

        switch node {
        case let row as SidebarRow: beginRename(of: row, holding: draft)
        case let section as SidebarSection: beginRename(of: section, holding: draft)
        default: break
        }
        // The edit box holds the focus, wherever it is; the selection reads
        // as unfocused, the way it does when focus leaves the list.
        if editingNode != nil { selectedRowView?.rendersUnemphasized = true }
    }

    /// Opens the rename on `node`'s row, holding `draft` in place of its
    /// name when one is given.
    private func beginRename(of node: SidebarRow, holding draft: String?) {
        guard let row = revealedRow(of: node) else { return }

        editingNode = node

        // Rename implies selection.
        if outlineView.selectedRow != row {
            outlineView.selectRowIndexes([row], byExtendingSelection: false)
        }
        if viewModel.selection != node.key { viewModel.selection = node.key }

        // Make the row visible before editing so `makeIfNecessary` returns the
        // on-screen cell rather than fabricating a detached one.
        outlineView.scrollRowToVisible(row)
        if let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: true)
            as? SidebarVMRowCellView
        {
            cell.beginRename(holding: draft)
        }
    }

    /// Opens the rename on `section`'s header, holding `draft` in place of
    /// its name when one is given. A header isn't selectable, so the
    /// selection stays where it is.
    private func beginRename(of section: SidebarSection, holding draft: String?) {
        let row = outlineView.row(forItem: section)
        guard row >= 0 else { return }
        editingNode = section
        outlineView.scrollRowToVisible(row)
        (outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarGroupHeaderCellView)?
            .beginRename(holding: draft)
    }

    /// Opens a rename of the `kind` `id` identifies on its section's header,
    /// holding `draft` in place of its name when one is given.
    func renameGroup(_ kind: VMGroupKind, _ id: UUID, holding draft: String? = nil) {
        viewModel.renameGroupInSidebar(kind, id)
        renameDraft = draft
        sync()
    }

    /// Opens a rename of `instance` on its row, holding `draft` in place of
    /// its name.
    private func renameVM(_ instance: VMInstance, holding draft: String) {
        viewModel.renameVMInSidebar(instance)
        renameDraft = draft
        sync()
    }

    /// Renames `instance` to `typed`, the text its row's edit was committed
    /// with. A name the library refuses opens the edit again, holding that
    /// name, once the refusal is dismissed — as a group's rename does.
    private func commitRename(of instance: VMInstance, to typed: String) {
        attempt(
            "Couldn\u{2019}t Rename the Virtual Machine",
            retry: { [weak self, weak instance] in
                guard let self, let instance else { return }
                renameVM(instance, holding: typed)
            }
        ) { try viewModel.commitRename(for: instance, newName: typed, from: .sidebar) }
    }

    private func endActiveEditingIfNeeded() {
        guard let node = editingNode else { return }
        editingNode = nil
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return }
        switch outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) {
        case let cell as SidebarVMRowCellView: cell.endRename()
        case let cell as SidebarGroupHeaderCellView: cell.endRename()
        default: break
        }
        // Settle the selection emphasis back to its natural state now that the
        // edit is torn down.
        selectedRowView?.settleEmphasis()
    }

    /// The selected row's view, `nil` while nothing is selected.
    private var selectedRowView: SidebarTableRowView? {
        let row = outlineView.selectedRow
        guard row >= 0 else { return nil }
        return outlineView.rowView(atRow: row, makeIfNecessary: false) as? SidebarTableRowView
    }

    /// Closes the rename session of `node` — a VM row or a section header —
    /// once its edit has ended on its own, by Return, Escape or a click away,
    /// then settles the selection's emphasis. A keyboard-ended edit's label
    /// has already handed the focus back to the outline view.
    ///
    /// The session closes here, with the edit, rather than on the next model
    /// pass: a rename reopened before that pass would otherwise find the
    /// session still open and open nothing.
    func renameEnded(in node: SidebarNode?) {
        if let node, editingNode === node { editingNode = nil }
        settleEmphasisAfterRename()
    }

    /// Settles the selection's emphasis after an edit ends, deferred to the
    /// next main-actor turn so the focus has moved — back to the outline view,
    /// or to wherever a commit-click landed — before it is read.
    private func settleEmphasisAfterRename() {
        Task { @MainActor [weak self] in
            // A rename opened since holds the focus, and the selection stays
            // unemphasized while its edit box is up.
            guard let self, self.editingNode == nil else { return }
            self.selectedRowView?.settleEmphasis()
        }
    }

    // MARK: - Double-click

    @objc private func rowDoubleClicked(_: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0, let instance = (outlineView.item(atRow: row) as? SidebarRow)?.entry.vm
        else { return }
        let capabilities = viewModel.capabilities
        if capabilities.isAvailable(.start, on: instance) {
            Task { await viewModel.start(instance) }
        } else if capabilities.isAvailable(.resume, on: instance) {
            Task { await viewModel.resume(instance) }
        }
    }

    // MARK: - Expansion persistence

    /// Collapses `section` when it was last saved collapsed, and expands it
    /// otherwise — so a section new to this sidebar, a smart group just
    /// created among them, opens expanded.
    private func applySavedExpansion(to section: SidebarSection) {
        if preferences.collapsedSidebarSections.contains(section.id.rawValue) {
            outlineView.collapseItem(section)
        } else {
            outlineView.expandItem(section)
        }
    }

    /// Saves `item`'s expansion when it is a section, keeping only sections
    /// the sidebar lists.
    ///
    /// One section at a time: the sections a load creates open one after
    /// another, so a snapshot of them all mid-way would save the ones not yet
    /// opened as collapsed.
    private func persistExpansion(of item: Any?, expanded: Bool) {
        guard let section = item as? SidebarSection else { return }
        var collapsed = Set(preferences.collapsedSidebarSections)
        if expanded {
            collapsed.remove(section.id.rawValue)
        } else {
            collapsed.insert(section.id.rawValue)
        }
        preferences.collapsedSidebarSections = tree.sections.map(\.id.rawValue).filter(collapsed.contains)
    }

    // MARK: - Content-fit width

    /// The sidebar width at which the longest VM name is fully visible, or `nil`
    /// when there's nothing to measure — no row laid out under an expanded
    /// section.
    ///
    /// Drives the split-view divider's Finder-style snap-to-fit.
    func widthToFitLongestRow() -> CGFloat? {
        let outlineWidth = outlineView.bounds.width
        let widest = (0..<outlineView.numberOfRows).compactMap { row -> CGFloat? in
            guard let node = outlineView.item(atRow: row) as? SidebarRow else { return nil }
            // Everything the row's level costs besides its cell: the
            // indentation before it and the inset the outline view keeps after
            // it, which a row under a group header has too.
            let cell = outlineView.frameOfCell(atColumn: 0, row: row)
            let chrome = cell.minX + max(outlineWidth - cell.maxX, 0)
            return chrome + contentWidth(of: node.entry)
        }.max()
        // The width the *outline view* must have — the split-view divider sits a
        // few points outboard of this, which the snap controller converts.
        return widest.map { $0 + Self.fitBreathingRoom }
    }

    private func contentWidth(of entry: LibraryEntry) -> CGFloat {
        let detail = rowDetail { entry }()
        switch entry {
        case .vm(let instance):
            return SidebarVMRowCellView.contentWidth(
                forName: instance.name, detail: detail,
                showsAgentAccessory: SidebarVMRowCellView.visibleAgentPresentation(
                    for: instance, installPromptDisabled: viewModel.agentInstallPromptDisabled) != nil,
                showsEphemeralAccessory: instance.hostState.ephemeralModeEnabled,
                showsUnreadableWarning: !instance.unreadableFiles.isEmpty,
                tagCount: viewModel.library.tags(of: instance).count
            )
        case .arriving:
            return SidebarVMRowCellView.contentWidth(
                forName: entry.name, detail: detail, showsAgentAccessory: false,
                showsEphemeralAccessory: false)
        case .unreadable(let bundle):
            return SidebarUnreadableRowCellView.contentWidth(forName: bundle.name)
        case .pending, .pendingImport:
            return SidebarVMRowCellView.contentWidth(
                forName: entry.name, detail: detail, showsAgentAccessory: false,
                showsEphemeralAccessory: false)
        }
    }

    /// Trailing slack added to the snap-to-fit width so the longest name isn't
    /// flush against the sidebar edge.
    private static let fitBreathingRoom: CGFloat = 12

    /// The outline view's current width, so the snap controller can derive the
    /// divider-to-outline offset from live geometry.
    var currentOutlineWidth: CGFloat { outlineView.bounds.width }
}

// MARK: - NSOutlineViewDelegate

extension SidebarViewController: NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        item is SidebarSection
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        item is SidebarRow
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        item is SidebarRow ? Self.leafRowHeight : Self.groupRowHeight
    }

    func outlineView(
        _ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any
    ) -> NSView? {
        switch item {
        case let section as SidebarSection: headerCell(for: section)
        case let header as SidebarGroupHeader: headerCell(title: header.title)
        case let placeholder as SidebarPlaceholder: placeholderCell(placeholder.text)
        case let row as SidebarRow:
            switch row.entry {
            case .arriving(let arrival): arrivalCell(arrival)
            case .unreadable(let bundle): unreadableCell(bundle)
            case .pending(let bundle): pendingCell(bundle)
            case .pendingImport(let pending): pendingImportCell(pending)
            case .vm(let instance): vmCell(instance, in: row)
            }
        default: nil
        }
    }

    private func headerCell(for section: SidebarSection) -> NSView {
        let cell = headerCell(title: section.title)
        configureHeader(cell, for: section)
        // Re-armed on remake, as a VM row's rename is.
        if editingNode === section { cell.beginRename() }
        return cell
    }

    private func headerCell(title: String) -> SidebarGroupHeaderCellView {
        let cell =
            outlineView.makeView(withIdentifier: Self.groupCellID, owner: nil)
            as? SidebarGroupHeaderCellView
            ?? {
                let made = SidebarGroupHeaderCellView()
                made.identifier = Self.groupCellID
                return made
            }()
        cell.configure(title: title)
        return cell
    }

    private func placeholderCell(_ text: String) -> NSView {
        let cell =
            outlineView.makeView(withIdentifier: Self.placeholderCellID, owner: nil) as? NSTableCellView
            ?? {
                let made = NSTableCellView()
                made.identifier = Self.placeholderCellID
                let label = NSTextField(labelWithString: "")
                label.translatesAutoresizingMaskIntoConstraints = false
                label.textColor = .secondaryLabelColor
                label.lineBreakMode = .byTruncatingTail
                made.addSubview(label)
                made.textField = label
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: made.leadingAnchor, constant: 4),
                    label.trailingAnchor.constraint(lessThanOrEqualTo: made.trailingAnchor),
                    label.centerYAnchor.constraint(equalTo: made.centerYAnchor),
                ])
                return made
            }()
        cell.textField?.stringValue = text
        return cell
    }

    private func arrivalCell(_ arrival: VMArrival) -> NSView {
        let cell =
            outlineView.makeView(
                withIdentifier: SidebarArrivalRowCellView.reuseIdentifier, owner: nil)
            as? SidebarArrivalRowCellView ?? SidebarArrivalRowCellView()
        cell.configure(
            arrival: arrival, detail: rowDetail { [weak arrival] in arrival.map(LibraryEntry.arriving) })
        return cell
    }

    /// A row's detail line, read live by its cell: the sort key's value while
    /// Show Details is on, `nil` otherwise. `entry` captures its object
    /// weakly, since the cell keeps the closure.
    private func rowDetail(_ entry: @escaping () -> LibraryEntry?) -> () -> String? {
        { [weak self] in
            guard let self, let entry = entry() else { return nil }
            let options = self.viewModel.sidebarOptions
            return options.showsDetails ? options.sort.detail(for: entry, at: self.clock.now) : nil
        }
    }

    private func unreadableCell(_ bundle: UnreadableVM) -> NSView {
        let cell =
            outlineView.makeView(
                withIdentifier: SidebarUnreadableRowCellView.reuseIdentifier, owner: nil)
            as? SidebarUnreadableRowCellView ?? SidebarUnreadableRowCellView()
        cell.configure(bundle: bundle)
        return cell
    }

    private func pendingCell(_ bundle: PendingBundle) -> NSView {
        let cell =
            outlineView.makeView(
                withIdentifier: SidebarArrivalRowCellView.reuseIdentifier, owner: nil)
            as? SidebarArrivalRowCellView ?? SidebarArrivalRowCellView()
        cell.configure(pending: bundle, detail: rowDetail { [weak bundle] in bundle.map(LibraryEntry.pending) })
        return cell
    }

    private func pendingImportCell(_ pending: PendingImport) -> NSView {
        let cell =
            outlineView.makeView(
                withIdentifier: SidebarArrivalRowCellView.reuseIdentifier, owner: nil)
            as? SidebarArrivalRowCellView ?? SidebarArrivalRowCellView()
        cell.configure(
            pendingImport: pending,
            detail: rowDetail { [weak pending] in pending.map(LibraryEntry.pendingImport) })
        return cell
    }

    private func vmCell(_ instance: VMInstance, in row: SidebarRow) -> NSView {
        let cell =
            outlineView.makeView(withIdentifier: SidebarVMRowCellView.reuseIdentifier, owner: nil)
            as? SidebarVMRowCellView ?? SidebarVMRowCellView()
        cell.configure(
            instance: instance,
            isRenaming: editingNode === row,
            installPromptDisabled: { [weak self] in
                self?.viewModel.agentInstallPromptDisabled ?? false
            },
            // Capture `instance` weakly: the cell stores these closures, so a
            // strong capture would keep a deleted VM alive until the cell is
            // recycled.
            agentDiskControl: { [weak self, weak instance] in
                guard let self, let instance else { return nil }
                return GuestAgentDiskControl.model(for: instance, in: self.viewModel.capabilities)
            },
            agentNudgeDismissible: { [weak self, weak instance] in
                guard let self, let instance else { return false }
                return self.viewModel.capabilities.isAvailable(
                    VMConfigurationKeyRegistry.agentInstallReminder, writing: String(false),
                    on: instance)
            },
            isBusy: { [weak instance] in
                instance?.lifecycle.operation != nil
            },
            detail: rowDetail { [weak instance] in instance.map(LibraryEntry.vm) },
            tags: { [weak self, weak instance] in
                guard let self, let instance else { return [] }
                return self.viewModel.library.tags(of: instance)
            },
            onCommitRename: { [weak self, weak instance, weak row] newName in
                guard let self, let instance else { return }
                self.commitRename(of: instance, to: newName)
                self.renameEnded(in: row)
            },
            onCancelRename: { [weak self, weak instance, weak row] in
                guard let self, let instance else { return }
                self.viewModel.cancelRename(for: instance, from: .sidebar)
                self.renameEnded(in: row)
            },
            onAgentDiskControl: { [weak self, weak instance] in
                guard let self, let instance else { return }
                Task { @MainActor [viewModel = self.viewModel] in await viewModel.toggleGuestAgentDisk(on: instance) }
            },
            onDismissAgentNudge: { [weak self, weak instance] in
                guard let self, let instance else { return }
                self.viewModel.dismissAgentInstallNudge(for: instance)
            }
        )
        return cell
    }

    /// Provides the custom ``SidebarTableRowView`` so a row renders its selection
    /// unemphasized (grey) while its name is being edited.
    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        if let reused = outlineView.makeView(
            withIdentifier: SidebarTableRowView.reuseID, owner: self) as? SidebarTableRowView
        {
            return reused
        }
        let rowView = SidebarTableRowView()
        rowView.identifier = SidebarTableRowView.reuseID
        return rowView
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        // Any selection change invalidates a pending slow-second-click rename
        // (which is only armed on a click of the already-selected row).
        outlineView.renameClicks.cancel()
        // Idempotent: a selection the model→view pass makes names the row the
        // model already resolves to, or the fallback row it then writes anyway.
        let row = outlineView.selectedRow
        if row >= 0, let node = outlineView.item(atRow: row) as? SidebarRow {
            if viewModel.selection != node.key { viewModel.selection = node.key }
        } else if let id = viewModel.selectedID,
            !viewModel.entries.contains(where: { $0.id == id })
        {
            // Empty selection clears the model only when the selected VM is
            // truly gone — a transient -1 from collapsing the group, or from an
            // update removing and reinserting the row, must not wipe a
            // still-valid selection.
            viewModel.selection = nil
        }
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        persistExpansion(of: notification.userInfo?["NSObject"], expanded: true)
        // Restore the highlight for a still-selected row that was hidden while
        // its group was collapsed.
        applySelectionFromModel(takingReveal: false)
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        persistExpansion(of: notification.userInfo?["NSObject"], expanded: false)
    }
}

// MARK: - Context menu

extension SidebarViewController {
    /// Builds the right-click menu for the clicked row, selecting it first
    /// (matching standard source-list behavior); a section's header opens the
    /// menu its button does.
    func contextMenu(forRow row: Int) -> NSMenu? {
        guard row >= 0 else { return nil }
        if let section = outlineView.item(atRow: row) as? SidebarSection {
            return viewMenu(for: section.id)
        }
        guard let node = outlineView.item(atRow: row) as? SidebarRow else { return nil }

        if outlineView.selectedRow != row {
            outlineView.selectRowIndexes([row], byExtendingSelection: false)
        }
        if viewModel.selection != node.key { viewModel.selection = node.key }

        return switch node.entry {
        case .arriving(let arrival): buildContextMenu(for: arrival)
        case .unreadable(let bundle): buildContextMenu(for: bundle)
        case .pending(let bundle): buildContextMenu(for: bundle)
        case .pendingImport(let pending): buildContextMenu(for: pending)
        case .vm(let instance): buildContextMenu(for: instance, in: node.key.section)
        }
    }

    /// An import whose read has not landed offers its cancel, which asks
    /// nothing first: the read has copied nothing.
    func buildContextMenu(for pending: PendingImport) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let cancel = NSMenuItem(
            title: VMArrival.Kind.importing.cancelLabel, action: #selector(menuCancelPendingImport(_:)),
            keyEquivalent: "")
        cancel.target = self
        cancel.representedObject = pending
        menu.addItem(cancel)
        return menu
    }

    /// A bundle whose read has not landed offers its place in the Finder.
    func buildContextMenu(for bundle: PendingBundle) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let reveal = NSMenuItem(
            title: "Show in Finder", action: #selector(menuShowPendingInFinder(_:)), keyEquivalent: "")
        reveal.target = self
        reveal.representedObject = bundle
        menu.addItem(reveal)
        return menu
    }

    /// A bundle Kernova can't read offers the config check, its place in the
    /// Finder, and the Trash.
    func buildContextMenu(for bundle: UnreadableVM) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = bundle
            return item
        }
        menu.addItem(item("Check Config Files\u{2026}", #selector(menuCheckConfigFiles(_:))))
        menu.addItem(item("Show in Finder", #selector(menuShowUnreadableInFinder(_:))))
        menu.addItem(.separator())
        menu.addItem(item("Move to Trash\u{2026}", #selector(menuMoveUnreadableToTrash(_:))))
        return menu
    }

    /// An arrival offers only the cancel of its create, clone or import.
    func buildContextMenu(for arrival: VMArrival) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let cancel = NSMenuItem(
            title: arrival.kind.cancelLabel, action: #selector(menuCancelPreparing(_:)),
            keyEquivalent: "")
        cancel.target = self
        cancel.representedObject = arrival
        menu.addItem(cancel)
        return menu
    }

    /// The menu of `instance`'s row in `section`.
    func buildContextMenu(for instance: VMInstance, in section: SidebarSectionID = .library) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let capabilities = viewModel.capabilities

        // Lifecycle
        var startItem: NSMenuItem?
        if capabilities.isApplicable(.start, to: instance) {
            if capabilities.isApplicable(.startInRecovery, to: instance)
                && !preferences.alwaysShowAdvancedOptions
            {
                // With an isAlternate pair at the very top, hiding the primary on
                // ⌥-hold collapses the visible top to index 1 while AppKit still
                // anchors the menu window on index 0's original coordinates, so every
                // row shifts down by one item's height. This zero-height item at
                // index 0 gives the "Start" pair a mid-menu pair's positioning.
                let dummy = NSMenuItem()
                dummy.view = NSView(frame: .zero)
                menu.addItem(dummy)
            }
            let start = item(instance.startAction.label, #selector(menuStart(_:)), instance)
            start.isEnabled = capabilities.isAvailable(.start, on: instance)
            menu.addItem(start)
            startItem = start
        }
        if capabilities.isApplicable(.startInRecovery, to: instance) {
            // An Option-alternate of "Start", or a plain always-visible item when
            // "Always show advanced options" is on. Recovery implies `.stopped`,
            // so "Start" was just added and immediately precedes this one —
            // required for alternate pairing.
            let recovery = item("Start in Recovery Mode…", #selector(menuStartRecovery(_:)), instance)
            recovery.isEnabled = capabilities.isAvailable(.startInRecovery, on: instance)
            if !preferences.alwaysShowAdvancedOptions {
                // Keyless Option-reveal: both items have an empty key equivalent, so the
                // primary's modifier mask must be cleared to [] (its default is [.command])
                // for AppKit to collapse the pair into ONE row. Otherwise the pair doesn't
                // merge and the menu gains a row — and shifts — when Option is held.
                startItem?.keyEquivalentModifierMask = []
                recovery.keyEquivalentModifierMask = [.option]
                recovery.isAlternate = true
            }
            menu.addItem(recovery)
        }
        if capabilities.isApplicable(.pause, to: instance) {
            let pause = item(AppCommandTitle.pause, #selector(menuPause(_:)), instance)
            pause.isEnabled = capabilities.isAvailable(.pause, on: instance)
            menu.addItem(pause)
        }
        if capabilities.isApplicable(.resume, to: instance) {
            let resume = item(AppCommandTitle.resume, #selector(menuResume(_:)), instance)
            resume.isEnabled = capabilities.isAvailable(.resume, on: instance)
            menu.addItem(resume)
        }
        let canStop = capabilities.isApplicable(.stop, to: instance)
        let discardsSavedState = capabilities.isApplicable(.discardSavedState, to: instance)
        let stopAction = capabilities.stopAction(for: instance)
        if canStop {
            let stop = item(stopAction.menuTitle, #selector(menuStop(_:)), instance)
            stop.isEnabled = capabilities.isAvailable(.stop, on: instance)
            // No zero-height anchor is needed for the Force Stop… pair: when a
            // graceful stop is offered, a Pause or Resume item always precedes
            // "Stop", so the pair is never at index 0 and the menu can't shift
            // on ⌥-press.
            addPowerRow(
                stop, anyway: ("Stop Anyway…", #selector(menuStopAnyway(_:))),
                force: ("Force Stop…", #selector(menuForceStop(_:))), for: instance, to: menu)
        }
        if capabilities.isApplicable(.restart, to: instance) {
            let restart = item(AppCommandTitle.restart, #selector(menuRestart(_:)), instance)
            restart.isEnabled = capabilities.isAvailable(.restart, on: instance)
            addPowerRow(
                restart, anyway: ("Restart Anyway…", #selector(menuRestartAnyway(_:))),
                force: ("Force Restart…", #selector(menuForceRestart(_:))), for: instance, to: menu)
        }
        if let offer = capabilities.cancelRestartOffer(for: instance) {
            let cancelRestart = item(offer.title, #selector(menuCancelRestart(_:)), instance)
            cancelRestart.isEnabled = offer.isEnabled
            cancelRestart.subtitle = offer.reason
            menu.addItem(cancelRestart)
        }
        if discardsSavedState {
            // Listed whatever its state, disabled when there is nothing behind
            // it: an Ephemeral VM already resting on its baseline would revert
            // to what it is already holding, and the greying is what tells the
            // user so. The stop slot's own selector, so the title and the
            // command come from `stopAction` together.
            let discard = item(stopAction.menuTitle, #selector(menuStop(_:)), instance)
            discard.isEnabled = capabilities.isStopActionAvailable(on: instance)
            menu.addItem(discard)
        }

        // State
        let canSuspend = capabilities.isApplicable(.suspend, to: instance)
        let canTakeSnapshot = capabilities.isApplicable(.takeSnapshot, to: instance)
        let canRevert = capabilities.isApplicable(.revertToSnapshot, to: instance)
        if canSuspend || canTakeSnapshot || canRevert {
            menu.addItem(.separator())
        }
        if canSuspend {
            let suspend = item(AppCommandTitle.suspend, #selector(menuSuspend(_:)), instance)
            suspend.isEnabled = capabilities.isAvailable(.suspend, on: instance)
            menu.addItem(suspend)
        }
        if canTakeSnapshot {
            let takeSnapshot = item(
                AppCommandTitle.takeSnapshot + "\u{2026}", #selector(menuTakeSnapshot(_:)), instance)
            takeSnapshot.isEnabled = capabilities.isAvailable(.takeSnapshot, on: instance)
            menu.addItem(takeSnapshot)
        }
        if canRevert {
            let revert = NSMenuItem(title: SnapshotRevertMenu.title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: SnapshotRevertMenu.title)
            SnapshotRevertMenu.rebuild(
                submenu, for: instance,
                isEnabled: capabilities.isAvailable(.revertToSnapshot, on: instance),
                target: self, action: #selector(menuRevertToSnapshot(_:)))
            revert.submenu = submenu
            menu.addItem(revert)
        }

        // Display
        if capabilities.isApplicable(.togglePopOut, to: instance) {
            menu.addItem(.separator())
            menu.addItem(
                responderItem(
                    instance.isDisplayDetached ? "Pop In Display" : "Pop Out Display",
                    #selector(AppDelegate.togglePopOut(_:)), instance
                ))
            menu.addItem(
                responderItem(
                    instance.isInFullscreen ? "Exit Fullscreen Display" : "Fullscreen Display",
                    #selector(AppDelegate.toggleFullscreen(_:)), instance
                ))
        }

        // Folders
        menu.addItem(.separator())
        menu.addItem(viewMenu.addToFolderItem(entry: instance.id, folders: viewModel.library.folders))
        if let folder = section.folderID {
            menu.addItem(viewMenu.removeFromFolderItem(entry: instance.id, folder: folder))
        }

        // Tags
        menu.addItem(
            viewMenu.tagsItem(
                entry: instance.id, assigned: Set(viewModel.library.tags(of: instance).map(\.id)),
                isEnabled: capabilities.isAvailable(.editTags, on: instance)))

        menu.addItem(.separator())

        // Management
        let rename = item(AppCommandTitle.rename, #selector(menuRename(_:)), instance)
        rename.isEnabled = capabilities.isAvailable(.rename, on: instance)
        menu.addItem(rename)

        let cloneItems = preferences.cloneMenuItems(for: instance.configuration)
        let clone = item(cloneItems.primary.title, #selector(menuClone(_:)), instance)
        clone.isEnabled = capabilities.isAvailable(.clone, on: instance)
        menu.addItem(clone)
        // An ⌥-alternate of Clone making the other outcome, where the VM offers
        // one. Mid-menu (Rename precedes), so no anchor item is needed.
        if let alternate = cloneItems.alternate {
            let cloneAlternate = item(alternate.title, #selector(menuCloneAlternate(_:)), instance)
            cloneAlternate.isEnabled = clone.isEnabled
            if !preferences.alwaysShowAdvancedOptions {
                clone.keyEquivalentModifierMask = []
                cloneAlternate.keyEquivalentModifierMask = [.option]
                cloneAlternate.isAlternate = true
            }
            menu.addItem(cloneAlternate)
        }

        menu.addItem(item(AppCommandTitle.showInFinder, #selector(menuShowInFinder(_:)), instance))
        if !instance.unreadableFiles.isEmpty {
            menu.addItem(item("Check Config Files\u{2026}", #selector(menuCheckConfigFiles(_:)), instance))
        }

        menu.addItem(.separator())

        // "Move to Trash…" gathers input (which externals to delete), so the
        // ellipsis is correct here.
        let trash = item(AppCommandTitle.moveToTrash + "\u{2026}", #selector(menuMoveToTrash(_:)), instance)
        trash.isEnabled = capabilities.isAvailable(.delete, on: instance)
        menu.addItem(trash)
        // An ⌥-alternate of "Move to Trash…". This pair sits at the menu's end, so
        // collapsing the primary can't shift the menu; no anchor item is needed.
        let deleteImmediately = item("Delete Immediately…", #selector(menuDeleteImmediately(_:)), instance)
        deleteImmediately.isEnabled = trash.isEnabled
        if !preferences.alwaysShowAdvancedOptions {
            trash.keyEquivalentModifierMask = []
            deleteImmediately.keyEquivalentModifierMask = [.option]
            deleteImmediately.isAlternate = true
        }
        menu.addItem(deleteImmediately)

        return menu
    }

    private func item(_ title: String, _ action: Selector, _ instance: VMInstance) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        menuItem.target = self
        menuItem.representedObject = instance
        menuItem.isEnabled = true
        return menuItem
    }

    /// Adds one power verb's row: `primary`, its Anyway form where the guest's
    /// agents offer it (``VMCapability/stopAnyway``), and its Force form
    /// (``VMCapability/forceStop``).
    ///
    /// The Force form is `primary`'s Option alternate, so it follows `primary`
    /// directly, as AppKit pairs an alternate only with the item before it;
    /// with "Always show advanced options" on, the three are plain items in
    /// the menu bar's order.
    private func addPowerRow(
        _ primary: NSMenuItem, anyway: (title: String, action: Selector),
        force: (title: String, action: Selector), for instance: VMInstance, to menu: NSMenu
    ) {
        let capabilities = viewModel.capabilities
        menu.addItem(primary)
        let forceItem = item(force.title, force.action, instance)
        forceItem.isEnabled = capabilities.isAvailable(.forceStop, on: instance)
        let advanced = preferences.alwaysShowAdvancedOptions
        if !advanced {
            // Keyless Option-reveal: the primary's mask is cleared to [] (its
            // default is [.command]) so AppKit collapses the pair into one row.
            primary.keyEquivalentModifierMask = []
            forceItem.keyEquivalentModifierMask = [.option]
            forceItem.isAlternate = true
            menu.addItem(forceItem)
        }
        if capabilities.isApplicable(.stopAnyway, to: instance) {
            let anywayItem = item(anyway.title, anyway.action, instance)
            anywayItem.isEnabled = capabilities.isAvailable(.stopAnyway, on: instance)
            menu.addItem(anywayItem)
        }
        if advanced { menu.addItem(forceItem) }
    }

    /// A menu item dispatched down the responder chain (target `nil`) so the
    /// app delegate handles it — used for the display pop-out/fullscreen toggles.
    ///
    /// Carries the clicked row's VM so the delegate acts on it: its own
    /// key-window rule would otherwise name whichever VM's display window is in
    /// front.
    private func responderItem(_ title: String, _ action: Selector, _ instance: VMInstance)
        -> NSMenuItem
    {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        menuItem.target = nil
        menuItem.representedObject = instance
        menuItem.isEnabled = true
        return menuItem
    }

    // MARK: Actions

    @objc private func menuStart(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        Task { await viewModel.start(instance) }
    }

    @objc private func menuStartRecovery(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        viewModel.requestStartInRecovery(instance)
    }

    @objc private func menuPause(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        Task { await viewModel.pause(instance) }
    }

    @objc private func menuResume(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        Task { await viewModel.resume(instance) }
    }

    @objc private func menuStop(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        Task { await viewModel.stop(instance) }
    }

    @objc private func menuRestart(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        Task { await viewModel.restart(instance) }
    }

    @objc private func menuCancelRestart(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        Task { await viewModel.cancelRestart(instance) }
    }

    @objc private func menuForceStop(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        viewModel.requestForceStop(instance)
    }

    @objc private func menuStopAnyway(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        Task { await viewModel.stopAnyway(instance) }
    }

    @objc private func menuRestartAnyway(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        Task { await viewModel.restartAnyway(instance) }
    }

    @objc private func menuForceRestart(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        Task { await viewModel.forceRestart(instance) }
    }

    @objc private func menuSuspend(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        Task { await viewModel.save(instance) }
    }

    @objc private func menuTakeSnapshot(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        viewModel.requestTakeSnapshot(instance)
    }

    @objc private func menuRevertToSnapshot(_ sender: NSMenuItem) {
        guard let ref = sender.representedObject as? SnapshotMenuRef else { return }
        viewModel.requestRevert(ref.instance, to: ref.snapshot)
    }

    @objc private func menuRename(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        viewModel.renameVMInSidebar(instance)
    }

    @objc private func menuClone(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        viewModel.cloneVM(instance)
    }

    @objc private func menuCloneAlternate(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        viewModel.cloneVMAsAlternate(instance)
    }

    @objc private func menuShowInFinder(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        NSWorkspace.shared.activateFileViewerSelecting([instance.bundleURL])
    }

    @objc private func menuMoveToTrash(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        viewModel.requestDelete(instance)
    }

    @objc private func menuDeleteImmediately(_ sender: NSMenuItem) {
        guard let instance = sender.representedObject as? VMInstance else { return }
        viewModel.requestDelete(instance, permanently: true)
    }

    @objc private func menuCancelPreparing(_ sender: NSMenuItem) {
        guard let arrival = sender.representedObject as? VMArrival else { return }
        viewModel.requestCancelPreparing(arrival)
    }

    @objc private func menuCancelPendingImport(_ sender: NSMenuItem) {
        (sender.representedObject as? PendingImport)?.cancel()
    }

    @objc private func menuCheckConfigFiles(_: NSMenuItem) {
        viewModel.showConfigCheck()
    }

    @objc private func menuShowUnreadableInFinder(_ sender: NSMenuItem) {
        guard let bundle = sender.representedObject as? UnreadableVM else { return }
        NSWorkspace.shared.activateFileViewerSelecting([bundle.bundleURL])
    }

    @objc private func menuShowPendingInFinder(_ sender: NSMenuItem) {
        guard let bundle = sender.representedObject as? PendingBundle else { return }
        NSWorkspace.shared.activateFileViewerSelecting([bundle.bundleURL])
    }

    /// Asks before the whole bundle goes to the Trash.
    @objc private func menuMoveUnreadableToTrash(_ sender: NSMenuItem) {
        guard let bundle = sender.representedObject as? UnreadableVM, let window = view.window
        else { return }
        presentSheetAlert(
            AlertConfiguration(
                title: "Move \u{201C}\(bundle.name)\u{201D} to the Trash?",
                message: "The virtual machine\u{2019}s bundle moves to the Trash with everything in it.",
                buttons: [
                    AlertButton("Move to Trash", role: .destructive) { [weak self] in
                        guard let self else { return }
                        Task { await self.viewModel.moveToTrash(bundle) }
                    },
                    AlertButton("Cancel", role: .cancel),
                ]),
            in: window)
    }
}

// MARK: - Outline view subclass

/// `NSOutlineView` subclass that routes right-clicks to a controller-supplied
/// menu builder, and begins a rename on a Finder-style slow second click of an
/// already-selected row's name.
final class SidebarOutlineView: NSOutlineView {
    var contextMenuForRow: ((Int) -> NSMenu?)?

    /// Starts a VM row's rename on a slow second click on its name. A
    /// double-click is Start/Resume, the `doubleAction`, and drops a pending
    /// rename.
    private(set) lazy var renameClicks = InPlaceRenameClicks<AnyObject>(
        table: self, doubleClickBegins: false,
        item: { [unowned self] row in self.item(atRow: row) as AnyObject? },
        row: { [unowned self] item in
            let row = self.row(forItem: item)
            return row >= 0 ? row : nil
        },
        isOverName: { [unowned self] point, row in self.isClick(point, overNameOfRow: row) })

    /// Every group row's Show/Hide control the outline view has made,
    /// captured where AppKit asks for one by
    /// `NSOutlineView.showHideButtonIdentifier`.
    private let showHideButtons = NSHashTable<NSView>.weakObjects()

    override func makeView(
        withIdentifier identifier: NSUserInterfaceItemIdentifier, owner: Any?
    ) -> NSView? {
        let view = super.makeView(withIdentifier: identifier, owner: owner)
        if identifier == NSOutlineView.showHideButtonIdentifier, let view {
            showHideButtons.add(view)
        }
        return view
    }

    /// The Show/Hide control `rowView` holds, `nil` when it holds none.
    func showHideButton(in rowView: NSView) -> NSView? {
        showHideButtons.allObjects.first { $0.isDescendant(of: rowView) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        return contextMenuForRow?(row(at: point))
    }

    override func mouseDown(with event: NSEvent) {
        renameClicks.mouseDown(with: event) {
            super.mouseDown(with: $0)
            return self.window?.mouseLocationOutsideOfEventStream ?? $0.locationInWindow
        }
    }

    private func isClick(_ point: NSPoint, overNameOfRow row: Int) -> Bool {
        guard let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarVMRowCellView
        else { return false }
        return cell.isPointOverName(cell.convert(point, from: self))
    }
}

// MARK: - Row view subclass

/// Source-list row view that renders its selection *unemphasized* — the lighter
/// "selected but not focused" grey — while a rename is being edited anywhere in
/// the sidebar, as it does when focus leaves the list.
///
/// Without this the selection stays emphasized (accent blue) during editing:
/// `NSTableRowView`'s emphasis reports `true` whenever the table *contains* the
/// first responder, and the field editor is a descendant.
final class SidebarTableRowView: NSTableRowView {
    static let reuseID = NSUserInterfaceItemIdentifier("SidebarTableRow")

    /// Set on the selected row while a rename is being edited.
    ///
    /// Setting the stored `isEmphasized` to `false` rebuilds the source-list
    /// selection material as grey now — a bare `needsDisplay` doesn't refresh it;
    /// the getter override then keeps it grey even if the table re-reads it.
    var rendersUnemphasized = false {
        didSet {
            guard rendersUnemphasized != oldValue, rendersUnemphasized else { return }
            super.isEmphasized = false
        }
    }

    override var isEmphasized: Bool {
        get { rendersUnemphasized ? false : super.isEmphasized }
        set { super.isEmphasized = newValue }
    }

    /// Rebuilds the cached selection material to the row's **natural** emphasis
    /// after an edit ends: blue when the table is the focused first responder in a
    /// key window, grey otherwise.
    ///
    /// The source-list material only rebuilds on a *changed* `isEmphasized` set —
    /// during the edit the stored value was forced `false` — so the setter is
    /// toggled to force the rebuild.
    func settleEmphasis() {
        rendersUnemphasized = false
        let emphasized = naturalEmphasis
        super.isEmphasized = !emphasized
        super.isEmphasized = emphasized
    }

    /// `true` when this row's enclosing table view is (or contains) the window's
    /// first responder in a key window — i.e. the selection should read as the
    /// active, emphasized blue.
    private var naturalEmphasis: Bool {
        guard let window, window.isKeyWindow, let table = enclosingTableView,
            let responder = window.firstResponder as? NSView
        else { return false }
        return responder.isDescendant(of: table)
    }

    private var enclosingTableView: NSTableView? {
        var candidate = superview
        while let view = candidate {
            if let table = view as? NSTableView { return table }
            candidate = view.superview
        }
        return nil
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        rendersUnemphasized = false
    }

    /// Tells a header cell how far the Show/Hide control in this row reaches
    /// into it, once both have their frames.
    override func layout() {
        super.layout()
        guard let header = view(atColumn: 0) as? SidebarGroupHeaderCellView else { return }
        let showHide = (enclosingTableView as? SidebarOutlineView)?.showHideButton(in: self)
        header.trailingReserve =
            showHide.map { max(header.bounds.maxX - header.convert($0.bounds, from: $0).minX, 0) } ?? 0
    }
}

// MARK: - NSSearchFieldDelegate

extension SidebarViewController: NSSearchFieldDelegate {
    /// Escape in an empty search field hides it; with text, the field's own
    /// Escape clears it.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === searchField, commandSelector == #selector(NSResponder.cancelOperation(_:)),
            textView.string.isEmpty
        else { return false }
        hideSearchField()
        return true
    }
}
