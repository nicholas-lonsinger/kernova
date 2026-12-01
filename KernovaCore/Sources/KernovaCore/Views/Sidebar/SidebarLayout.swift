import Foundation
import KernovaCommandModel

/// The sidebar's rows as values: sections, each listing library entries
/// directly or under group headers.
///
/// ``project(entries:options:search:retaining:organization:context:)`` is the one function from the library
/// to a layout; ``SidebarTree`` turns a layout into the outline view's items.
/// Each list a layout holds — its sections, a section's groups, a list's
/// entries — keeps the first of any repeated identifier: a repeat would be a
/// second outline item under one key.
@MainActor
package struct SidebarLayout {
    @MainActor
    package struct Section {
        package let id: SidebarSectionID
        let title: String
        let content: Content
        /// What the section lists in place of rows when it has none; `nil` to
        /// list nothing.
        var emptyText: String? = nil
        /// The count its header shows: always for a smart group or a folder,
        /// and for the library while a filter or the search narrows it.
        package var count: Count? = nil
        /// Why the section lists nothing and can't, shown on hover; the
        /// sidebar shows a section with a notice disabled, and it never opens.
        var notice: String? = nil
    }

    @MainActor
    enum Content {
        case rows(Rows)
        case groups(Groups)

        var isEmpty: Bool {
            switch self {
            case .rows(let rows): rows.entries.isEmpty
            case .groups(let groups): groups.groups.allSatisfy { $0.rows.entries.isEmpty }
            }
        }
    }

    @MainActor
    struct Group {
        let id: SidebarGroupID
        let title: String
        let rows: Rows
    }

    /// A section's group headers in display order, each identifier at most once.
    @MainActor
    struct Groups {
        let groups: [Group]

        init(_ groups: [Group]) {
            self.groups = SidebarLayout.firstOfEach(groups, by: \.id)
        }
    }

    /// Entries in display order, each identifier at most once.
    @MainActor
    struct Rows {
        let entries: [LibraryEntry]

        init(_ entries: [LibraryEntry]) {
            self.entries = SidebarLayout.firstOfEach(entries, by: \.id)
        }
    }

    /// What the projection reads besides the entries and the options.
    @MainActor
    package struct Context {
        /// The SHA-256 of the guest agent payload this build bundles for each
        /// guest OS, which a VM's agents stand against; a guest OS absent
        /// until its hash is known.
        let bundledPayloadHashes: [VMGuestOS: Data]
        /// The library's named networks: a VM naming any other is on
        /// ``VMLibraryFilter/Network/unlisted``.
        let networks: VMNetworkDirectory.State
        /// The library's tags, in their order: a VM carries only these, so
        /// none while the file defining them can't be read (`nil`).
        let tags: [VMTag]?
        /// What a VM's network reads as — the text of
        /// ``NetworkModeChoice/label(of:entitlements:interfaces:networks:)``
        /// in the app. Asked for each VM while grouping by network, and by the
        /// filter menu.
        let networkTitle: (VMConfiguration) -> String

        /// What a filter reads of `entry`, `nil` for a bundle Kernova can't
        /// read.
        package func subject(of entry: LibraryEntry) -> VMLibraryFilter.Subject? {
            entry.filterSubject(bundledPayloadHashes: bundledPayloadHashes, networks: networks, tags: tags ?? [])
        }

        func subject(of instance: VMInstance) -> VMLibraryFilter.Subject {
            instance.filterSubject(bundledPayloadHashes: bundledPayloadHashes, networks: networks, tags: tags ?? [])
        }

        func subject(of arrival: VMArrival) -> VMLibraryFilter.Subject {
            arrival.filterSubject(bundledPayloadHashes: bundledPayloadHashes, networks: networks, tags: tags ?? [])
        }

        /// The names of the tags `hostState` assigns, in the library's order
        /// of its tags; `nil` while the file defining them can't be read.
        func tagNames(of hostState: VMHostState) -> [String]? {
            tags.map { $0.assigned(hostState.tags).map(\.name) }
        }
    }

    /// What a section's header counts.
    package enum Count: Equatable {
        /// How many VMs a smart group or a folder holds, while no search
        /// narrows it.
        case members(Int)
        /// How many VMs a narrowed section lists — a retained VM the filter no
        /// longer matches included — of how many it holds: a smart group or a
        /// folder its members, the library every VM.
        case narrowed(shown: Int, of: Int)

        /// The header's text for it: "3", or "2 of 7".
        package var text: String {
            switch self {
            case .members(let count): "\(count)"
            case .narrowed(let shown, let total): "\(shown) of \(total)"
            }
        }
    }

    static let noMatchesText = "No matching VMs"
    static let emptyFolderText = "Drag VMs here to add them"

    /// The section listed where the smart groups and folders go while the
    /// file holding them can't be read.
    static let unreadableOrganizationSection =
        Section(
            id: .unreadableOrganization, title: "Smart Groups and Folders Can\u{2019}t Be Read",
            content: .rows(Rows([])), notice: VMOrganizationDirectory.unreadableMessage)

    /// The sections in display order, each identifier at most once.
    package let sections: [Section]

    init(sections: [Section]) {
        self.sections = Self.firstOfEach(sections, by: \.id)
    }

    private static func firstOfEach<Element, ID: Hashable>(
        _ elements: [Element], by id: (Element) -> ID
    ) -> [Element] {
        var seen = Set<ID>()
        return elements.filter { seen.insert(id($0)).inserted }
    }

    /// The layout the sidebar shows for `entries`: a section for each of
    /// `organization`'s sections, in its order — the library's listing the
    /// entries `options` admits, in its order, under its groups. `search`
    /// narrows every section to the VMs it admits. While the file holding the
    /// smart groups and folders can't be read, one section saying so stands in
    /// their place, before the library's.
    ///
    /// The entry `retaining` names is listed in the library section whether
    /// or not the filter and the search admit it: the selected VM a change to
    /// its own values took out of them, which stays until the selection moves
    /// off it.
    static func project(
        entries: [LibraryEntry], options: SidebarViewOptions, search: SidebarNameSearch = SidebarNameSearch(),
        retaining: UUID? = nil, organization: ConfigFileState<[VMOrganizationDirectory.Section]> = .listed([.library]),
        context: Context
    ) -> SidebarLayout {
        // Every entry's subject is read, the retained one's included, so an
        // observation of the projection tracks every value the counts read.
        var subjects: [UUID: VMLibraryFilter.Subject] = [:]
        for entry in entries { subjects[entry.id] = context.subject(of: entry) }
        // A bundle Kernova can't read holds nothing a filter reads, and stays
        // listed so its way out stays in sight; the search reads its name as
        // its row shows it.
        let found = entries.filter { search.admits($0.name) }
        let matching = Set(found.filter { subjects[$0.id].map(options.filter.admits) ?? true }.map(\.id))
        let shown = options.sort.ordered(entries.filter { $0.id == retaining || matching.contains($0.id) })
        let content: Content =
            switch options.grouping {
            case .none: .rows(Rows(shown))
            case let grouping:
                .groups(Groups(groups(of: shown, by: grouping, subjects: subjects, context: context)))
            }
        let narrowed = options.filter.isActive || search.isActive
        let library = Section(
            id: .library, title: "Virtual Machines", content: content,
            emptyText: narrowed && !entries.isEmpty ? noMatchesText : nil,
            count: narrowed ? .narrowed(shown: shown.count, of: entries.count) : nil)
        switch organization {
        case .listed(let sections):
            return SidebarLayout(
                sections: sections.map { listed in
                    switch listed {
                    case .smartGroup(let group):
                        section(for: group, entries: entries, subjects: subjects, search: search, sort: options.sort)
                    case .folder(let folder):
                        section(for: folder, entries: entries, search: search, sort: options.sort)
                    case .library: library
                    }
                })
        case .unreadable:
            return SidebarLayout(sections: [unreadableOrganizationSection, library])
        }
    }

    /// `folder`'s section: its members the library lists that `search`
    /// admits, in `sort`'s order — under the manual sort, the folder's own —
    /// with their count.
    private static func section(
        for folder: VMFolder, entries: [LibraryEntry], search: SidebarNameSearch, sort: VMLibrarySort
    ) -> Section {
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let members = folder.members.compactMap { byID[$0] }
        let shown = members.filter { search.admits($0.name) }
        return Section(
            id: .folder(folder.id), title: folder.name, content: .rows(Rows(sort.ordered(shown))),
            emptyText: search.isActive && !members.isEmpty ? noMatchesText : emptyFolderText,
            count: count(shown: shown.count, of: members.count, search: search))
    }

    /// `group`'s section: the entries its filter and `search` admit, in
    /// `sort`'s order, with their count. It retains no entry, so a row whose VM
    /// stops matching leaves it and the selection falls back by
    /// ``resolve(_:)``.
    private static func section(
        for group: VMSmartGroup, entries: [LibraryEntry], subjects: [UUID: VMLibraryFilter.Subject],
        search: SidebarNameSearch, sort: VMLibrarySort
    ) -> Section {
        let members = entries.filter { subjects[$0.id].map(group.filter.admits) ?? false }
        let shown = members.filter { search.admits($0.name) }
        return Section(
            id: .smartGroup(group.id), title: group.name, content: .rows(Rows(sort.ordered(shown))),
            emptyText: noMatchesText, count: count(shown: shown.count, of: members.count, search: search))
    }

    /// A smart group's or a folder's count: its members, or while `search`
    /// narrows it, how many of them it lists.
    private static func count(shown: Int, of members: Int, search: SidebarNameSearch) -> Count {
        search.isActive ? .narrowed(shown: shown, of: members) : .members(members)
    }

    /// One group per distinct value of `grouping` among `entries`, in that
    /// value's order, each listing its entries in `entries`' order. An entry
    /// with several values — a VM carrying several tags — is listed under
    /// each.
    private static func groups(
        of entries: [LibraryEntry], by grouping: SidebarGrouping,
        subjects: [UUID: VMLibraryFilter.Subject], context: Context
    ) -> [Group] {
        var pending: [Pending] = []
        for entry in entries {
            let subject = subjects[entry.id]
            let keys =
                subject.map { groupKeys(of: $0, by: grouping, context: context) } ?? [subjectlessGroupKey(of: entry)]
            for key in keys {
                if let index = pending.firstIndex(where: { $0.key == key }) {
                    pending[index].entries.append(entry)
                    continue
                }
                let title: String =
                    switch (grouping, subject, entry.configuration) {
                    case (.network, let subject?, let configuration?):
                        networkTitle(subject.network, of: configuration, context: context)
                    default: key.title
                    }
                pending.append(Pending(key: key, title: title, entries: [entry]))
            }
        }
        pending.sort { lhs, rhs in
            if lhs.key.rank != rhs.key.rank { return lhs.key.rank < rhs.key.rank }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
        return pending.map { group in
            Group(
                id: SidebarGroupID(rawValue: "\(grouping.rawValue):\(group.key.value)"), title: group.title,
                rows: Rows(group.entries))
        }
    }

    /// The group of the bundles Kernova can't read, which hold none of the
    /// values a grouping reads, after every other group.
    private static let unreadableGroupKey = GroupKey(
        value: "unreadable", rank: .max, title: UnreadableVM.statusText)

    /// The group of the bundles whose read has not landed — in the VMs folder,
    /// or an import's source — which hold none of the values a grouping reads
    /// yet, after every group of VMs.
    private static let pendingGroupKey = GroupKey(
        value: "pending", rank: .max - 1, title: PendingBundle.statusText)

    /// The group of `entry`, a bundle that is no VM and so holds none of the
    /// values a grouping reads.
    private static func subjectlessGroupKey(of entry: LibraryEntry) -> GroupKey {
        switch entry {
        case .pending, .pendingImport: pendingGroupKey
        case .vm, .arriving, .unreadable: unreadableGroupKey
        }
    }

    /// A group's identity — the value its members share — and where it sorts.
    private struct GroupKey: Equatable {
        let value: String
        let rank: Int
        /// The title, for every grouping but Network, whose title comes from a
        /// member's configuration.
        let title: String
    }

    private struct Pending {
        let key: GroupKey
        let title: String
        var entries: [LibraryEntry]
    }

    /// The title of the group listing the VMs that carry no tag.
    static let untaggedGroupTitle = "No Tags"

    /// The title of the one group every VM is listed under, by tag, while
    /// the file defining the tags can't be read.
    static let unreadableTagsGroupTitle = "Tags Can\u{2019}t Be Read"

    /// The groups `subject` is listed under: one per value, but one per tag it
    /// carries — in the library's order of its tags — or the untagged group;
    /// by tag while the tags can't be read, one group saying so.
    private static func groupKeys(
        of subject: VMLibraryFilter.Subject, by grouping: SidebarGrouping, context: Context
    ) -> [GroupKey] {
        switch grouping {
        case .none:
            preconditionFailure("An ungrouped section has no groups")
        case .guestOS:
            [
                GroupKey(
                    value: subject.guestOS.rawValue,
                    rank: VMGuestOS.allCases.firstIndex(of: subject.guestOS) ?? 0,
                    title: subject.guestOS.displayName)
            ]
        case .state:
            [
                GroupKey(
                    value: subject.state.rawValue,
                    rank: VMStateBucket.allCases.firstIndex(of: subject.state) ?? 0,
                    title: subject.state.displayName)
            ]
        case .network:
            [GroupKey(value: subject.network.rawValue, rank: networkRank(subject.network), title: "")]
        case .tag:
            if let tags = context.tags {
                subject.tags.isEmpty
                    ? [GroupKey(value: "none", rank: tags.count, title: untaggedGroupTitle)]
                    : tags.enumerated().compactMap { rank, tag in
                        subject.tags.contains(tag.id)
                            ? GroupKey(value: tag.id.uuidString, rank: rank, title: tag.name) : nil
                    }
            } else {
                [GroupKey(value: "tagsUnreadable", rank: 0, title: unreadableTagsGroupTitle)]
            }
        }
    }

    /// What `network` reads as, given a VM on it whose configuration is
    /// `configuration`.
    package static func networkTitle(
        _ network: VMLibraryFilter.Network, of configuration: VMConfiguration, context: Context
    ) -> String {
        network == .unlisted ? NetworkModeChoice.unlistedNetworkTitle : context.networkTitle(configuration)
    }

    /// What a network a filter holds reads as where no VM is on it to name it.
    ///
    /// A named network the library no longer lists — deleted since the filter
    /// was saved — reads apart from ``VMLibraryFilter/Network/unlisted``: the
    /// filter still holds it, and it admits no VM.
    package static func heldNetworkTitle(
        _ network: VMLibraryFilter.Network, networks: VMNetworkDirectory.State
    ) -> String {
        if network == .anyBridged { return anyBridgedTitle }
        guard let choice = network.choice else { return NetworkModeChoice.unlistedNetworkTitle }
        if case .vmnet(let kind, .network(let id)) = choice,
            case .unlisted = VMNetworkName(id, kind: kind, in: networks)
        {
            return heldUnlistedNetworkTitle
        }
        return choice.label(attachable: true, interfaces: [], networks: networks).text
    }

    /// How a filter names a network it holds that the library no longer lists.
    static let heldUnlistedNetworkTitle = "Network No Longer in This Library"

    /// How a filter names ``VMLibraryFilter/Network/anyBridged``.
    static let anyBridgedTitle = "Any Bridged Interface"

    /// Where a network sorts among others: the order the Mode picker lists
    /// its choices in, with ``VMLibraryFilter/Network/unlisted`` after the
    /// vmnet networks and ``VMLibraryFilter/Network/anyBridged`` before
    /// Automatic. A named network a filter holds sorts with its mode's named
    /// networks, listed or not.
    package static func networkRank(_ network: VMLibraryFilter.Network) -> Int {
        let slot: NetworkRankSlot =
            switch network.choice {
            case .vmnet(.nat, .common)?: .natCommon
            case .vmnet(.nat, .isolated)?: .natIsolated
            case .vmnet(.nat, .network)?: .natNetwork
            case .vmnet(.hostOnly, .common)?: .hostOnlyCommon
            case .vmnet(.hostOnly, .isolated)?: .hostOnlyIsolated
            case .vmnet(.hostOnly, .network)?: .hostOnlyNetwork
            case .bridged(nil)?: .bridgedAutomatic
            case .bridged?: .bridgedInterface
            case .none?: .none
            case nil: network == .anyBridged ? .anyBridged : .unlisted
            }
        return slot.rawValue
    }

    /// ``networkRank(_:)``'s slots, in order.
    private enum NetworkRankSlot: Int {
        case natCommon, natIsolated, natNetwork
        case hostOnlyCommon, hostOnlyIsolated, hostOnlyNetwork
        case unlisted
        case anyBridged, bridgedAutomatic, bridgedInterface
        case none
    }

    /// Every row's key, in display order.
    var rowKeys: [SidebarRowKey] {
        sections.flatMap { section in
            switch section.content {
            case .rows(let rows):
                rows.entries.map { SidebarRowKey(section: section.id, group: nil, entryID: $0.id) }
            case .groups(let groups):
                groups.groups.flatMap { group in
                    group.rows.entries.map {
                        SidebarRowKey(section: section.id, group: group.id, entryID: $0.id)
                    }
                }
            }
        }
    }

    /// Where a selection of `selection`'s row stands in this layout: that row
    /// itself, else the entry's first row in the same section, else its first
    /// row in the library section; `nil` when neither lists the entry. A
    /// selection never moves to a section it wasn't made in other than the
    /// library's.
    func resolve(_ selection: SidebarRowKey) -> SidebarRowKey? {
        let rows = rowKeys.filter { $0.entryID == selection.entryID }
        if rows.contains(selection) { return selection }
        return rows.first { $0.section == selection.section } ?? rows.first { $0.section == .library }
    }

    /// Where a reveal starting from `preferred` goes: the row
    /// ``resolve(_:)`` lands on, else the entry's first row in whichever
    /// section lists it; `nil` when no section does.
    func revealTarget(_ preferred: SidebarRowKey) -> SidebarRowKey? {
        resolve(preferred) ?? rowKeys.first { $0.entryID == preferred.entryID }
    }

    /// Where `selection` stands once this layout is shown: on the row it
    /// resolves to; on nothing when its entry is still in the library
    /// (`libraryHolds`) but no row lists it; on the first row when its entry
    /// has left the library.
    func reconciled(
        _ selection: SidebarRowKey?, libraryHolds: (UUID) -> Bool
    ) -> SidebarRowKey? {
        guard let selection else { return nil }
        if let row = resolve(selection) { return row }
        return libraryHolds(selection.entryID) ? nil : rowKeys.first
    }

    /// The `toOffset` that `Array.move(fromOffsets:toOffset:)` takes to move
    /// `moved` within the manual `order` so that it lands at `visibleIndex`
    /// among the rows a section shows, `visible`: just before the visible
    /// neighbor now at that index, or just after the last visible row when the
    /// index is past it. `nil` for a drop into the row's own gap, or one that
    /// leaves it where it is.
    package static func manualOrderOffset(
        moving moved: UUID, toVisibleIndex visibleIndex: Int, amongVisible visible: [UUID],
        in order: [UUID]
    ) -> Int? {
        guard let source = order.firstIndex(of: moved) else { return nil }
        let target = min(max(visibleIndex, 0), visible.count)
        if let visibleSource = visible.firstIndex(of: moved),
            target == visibleSource || target == visibleSource + 1
        {
            return nil
        }
        let destination: Int
        if target < visible.count {
            guard let neighbor = order.firstIndex(of: visible[target]) else { return nil }
            destination = neighbor
        } else {
            guard let last = visible.last, let trailing = order.firstIndex(of: last) else {
                return nil
            }
            destination = trailing + 1
        }
        guard destination != source, destination != source + 1 else { return nil }
        return destination
    }
}
