#if canImport(Darwin) || os(Linux)
import KernovaClipboardItems
import KernovaWire

/// How an X11 clipboard names the wire's types: a closed table, UTF-8 text the only text. `STRING`, `TEXT`,
/// `COMPOUND_TEXT` and `text/plain` without a charset are never offered or asked for, so no owner is asked for Latin-1.
struct X11TypeVocabulary: ClipboardTypeVocabulary {
    /// Each content an X11 clipboard carries, in the order a read offers them: its wire types, each with the targets
    /// it is offered as when publishing and the filename extensions a file of it has. A read takes one wire type of
    /// each content, the first with a target the owner lists, and asks for the first of its targets the owner lists.
    ///
    /// The image types are one content: an owner lists every encoding its image library writes, all of one picture,
    /// and one it lists can answer with no bytes (observed: Firefox on Ubuntu 26.04.1 answered `image/tiff` so). Their
    /// extensions are shared-mime-info 2.4's globs for them (`data/freedesktop.org.xml.in`), which GNOME types a file
    /// by.
    static let table: [[(mime: String, targets: [String], extensions: [String])]] = [
        [("text/html", ["text/html"], [])],
        [("text/rtf", ["text/rtf"], [])],
        [("text/plain", ["UTF8_STRING", "text/plain;charset=utf-8"], [])],
        [
            ("image/png", ["image/png"], ["png"]),
            ("image/tiff", ["image/tiff"], ["tif", "tiff"]),
            ("image/jpeg", ["image/jpeg"], ["jpg", "jpeg", "jpe", "jfif"]),
            ("image/gif", ["image/gif"], ["gif"]),
            ("image/webp", ["image/webp"], ["webp"]),
            ("image/bmp", ["image/bmp"], ["bmp", "dib"]),
            ("image/svg+xml", ["image/svg+xml"], ["svg"]),
        ],
    ]

    /// The target a copy of files names them by, as RFC 2483's `text/uri-list`: read from an owner that lists it.
    static let fileList = "text/uri-list"

    /// The wire type whose holding is emptied when it is all the holding has and its bytes are none: GNOME clears
    /// the clipboard, at a screen lock among other times, by owning it with an empty text.
    static let plainText = "text/plain"

    /// Why the far side's files are not published: nil where this side serves them from a folder of its own
    /// (``ClipboardFileFolder``).
    let filesAbsence: ClipboardFilesAbsence?

    init(filesAbsence: ClipboardFilesAbsence?) {
        self.filesAbsence = filesAbsence
    }

    /// A selection is one owner's one set of targets.
    var carriesSeveralItems: Bool { false }

    /// A GNOME Files copy offers the file list and the files' paths as text, and no other content
    /// (`nautilus_clipboard_prepare_for_files`, Nautilus 50.2 `src/nautilus-clipboard.c:303`; GTK 4.22.4's file-list
    /// serializers), and Files' paste takes a picture over a file list (`paste_files`, `src/nautilus-files-view.c`,
    /// Nautilus 46.2:2882 and 50.2:2771).
    var carriesBytesBesideFiles: Bool { false }

    /// The type's MIME type when the table has it.
    func inlineName(for type: TypeDescriptor) -> String? {
        Self.table.joined().contains { $0.mime == type.mime } ? type.mime : nil
    }

    func filenameExtension(for type: TypeDescriptor) -> String? {
        Self.table.joined().first { $0.mime == type.mime }?.extensions.first
    }

    /// The type of a file named `name`, by its extension in any case; nil when the table has none for it.
    static func type(ofFileNamed name: String) -> TypeDescriptor? {
        guard let dot = name.lastIndex(of: ".") else { return nil }
        let fileExtension = name[name.index(after: dot)...].lowercased()
        guard let entry = table.joined().first(where: { $0.extensions.contains(fileExtension) }) else { return nil }
        var type = TypeDescriptor()
        type.mime = entry.mime
        return type
    }
}

/// The atoms this client names, interned in the order of ``names``.
public struct X11Atoms: Hashable, Sendable {
    let clipboard: X11Atom
    /// `XdndSelection`.
    let dragSelection: X11Atom
    /// `_NET_SUPPORTING_WM_CHECK`, by which the root window names a window of the window manager's (EWMH).
    let supportingWMCheck: X11Atom
    let targets: X11Atom
    let timestamp: X11Atom
    let incr: X11Atom
    /// The first property this connection's conversions are written to, and the one its timestamps are taken with.
    let property: X11Atom
    /// ``X11TypeVocabulary/fileList``.
    let fileList: X11Atom
    /// The name of ``property``, which the names of the connection's other conversion properties extend.
    let propertyName: String
    /// ``X11TypeVocabulary``'s table, each target its atom.
    let vocabulary: [[X11VocabularyEntry]]

    /// The names to intern, `conversionProperty` the name of ``property``, then the vocabulary's targets, then
    /// ``X11TypeVocabulary/fileList``, then `XdndSelection` and `_NET_SUPPORTING_WM_CHECK`.
    public static func names(conversionProperty: String) -> [String] {
        ["CLIPBOARD", "TARGETS", "TIMESTAMP", "INCR", conversionProperty] + vocabularyNames
            + [X11TypeVocabulary.fileList, "XdndSelection", "_NET_SUPPORTING_WM_CHECK"]
    }

    /// The atom naming `selection`.
    func atom(of selection: X11Selection) -> X11Atom {
        switch selection {
        case .clipboard: clipboard
        case .drag: dragSelection
        }
    }

    private static let vocabularyNames = X11TypeVocabulary.table.joined().flatMap(\.targets)

    /// The atoms `interned` names, one for each of ``names(conversionProperty:)`` in order; nil when the count is not
    /// theirs.
    public init?(interned: [X11Atom], conversionProperty: String) {
        guard interned.count == 8 + Self.vocabularyNames.count else { return nil }
        propertyName = conversionProperty
        clipboard = interned[0]
        targets = interned[1]
        timestamp = interned[2]
        incr = interned[3]
        property = interned[4]
        fileList = interned[5 + Self.vocabularyNames.count]
        dragSelection = interned[6 + Self.vocabularyNames.count]
        supportingWMCheck = interned[7 + Self.vocabularyNames.count]
        var next = 5
        vocabulary = X11TypeVocabulary.table.map { content in
            content.map { entry in
                defer { next += entry.targets.count }
                return X11VocabularyEntry(mime: entry.mime, targets: Array(interned[next..<next + entry.targets.count]))
            }
        }
    }

    /// The targets the wire type `mime` is offered as; none when the table does not carry it.
    func targets(offering mime: String) -> [X11Atom] {
        vocabulary.joined().first { $0.mime == mime }?.targets ?? []
    }
}

/// One row of ``X11TypeVocabulary``'s table, by atom.
struct X11VocabularyEntry: Hashable, Sendable {
    let mime: String
    let targets: [X11Atom]
}

/// What the connection's setup gave the selection engine.
public struct X11Setup: Hashable, Sendable {
    let root: X11Window
    let resourceBase: UInt32
    let resourceMask: UInt32
    /// The longest request the server takes, in bytes, with BIG-REQUESTS enabled.
    public let maximumRequestBytes: Int
    /// XFIXES' major opcode.
    let xfixes: UInt8
    let atoms: X11Atoms
    /// The requests the connection sent before the engine's first.
    public let requestsSent: UInt64

    public init(
        root: X11Window, resourceBase: UInt32, resourceMask: UInt32, maximumRequestBytes: Int, xfixes: UInt8,
        atoms: X11Atoms, requestsSent: UInt64
    ) {
        self.root = root
        self.resourceBase = resourceBase
        self.resourceMask = resourceMask
        self.maximumRequestBytes = maximumRequestBytes
        self.xfixes = xfixes
        self.atoms = atoms
        self.requestsSent = requestsSent
    }
}
#endif
