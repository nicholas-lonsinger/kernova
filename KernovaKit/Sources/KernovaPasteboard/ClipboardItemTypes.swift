import Foundation
import KernovaClipboardItems
import KernovaWire
import UniformTypeIdentifiers

extension TypeDescriptor {
    /// The descriptor of a pasteboard type: its UTI as the native name, and its
    /// MIME type when one names it: `text/plain` for UTF-8 plain text alone, and
    /// otherwise the type's preferred one.
    ///
    /// A dynamic (`dyn.*`) identifier travels as it is, so a legacy pasteboard
    /// type round-trips exactly between two Macs.
    public init(appleUTI uti: String) {
        self.init()
        native = [NativeTypeNamespace.appleUTI.qualified(uti)]
        if uti == Self.utf8PlainText {
            mime = Self.plainTextMIME
        } else if !Self.otherPlainText.contains(uti) {
            // The wire's MIME type carries no parameters.
            let preferred = UTType(uti)?.preferredMIMEType ?? ""
            mime = preferred.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces).lowercased()
        }
    }

    /// The pasteboard type this descriptor names on a Mac: its first Apple UTI,
    /// or else the declared type its MIME type maps to — UTF-8 plain text for
    /// `text/plain`; nil when neither names one.
    public var appleUTI: String? {
        let prefix = NativeTypeNamespace.appleUTI.qualified("")
        if let name = native.first(where: { $0.hasPrefix(prefix) && $0.count > prefix.count }) {
            return String(name.dropFirst(prefix.count))
        }
        if mime == Self.plainTextMIME { return Self.utf8PlainText }
        guard !mime.isEmpty, let type = UTType(mimeType: mime), !type.isDynamic else { return nil }
        return type.identifier
    }

    // The wire's `text/plain` is UTF-8 text, and AppKit's string type (`NSPasteboard.PasteboardType.string`) is
    // `public.utf8-plain-text`; `UTType` maps `text/plain` to `public.plain-text`, and gives the UTF-16 types
    // `text/plain` too, with a charset the wire drops.
    private static let plainTextMIME = "text/plain"
    private static let utf8PlainText = "public.utf8-plain-text"
    /// The Mac's other plain-text types, which no MIME type names.
    private static let otherPlainText: Set<String> = [
        "public.utf16-plain-text", "public.utf16-external-plain-text", "public.plain-text",
    ]
}

/// How a Mac pasteboard names the wire's types: by uniform type identifier.
public struct PasteboardTypeVocabulary: ClipboardTypeVocabulary {
    /// The Mac's vocabulary.
    public init() {}

    public var carriesFiles: Bool { true }

    public var carriesSeveralItems: Bool { true }

    /// `type`'s pasteboard type (``TypeDescriptor/appleUTI``), unless it is one no representation crosses as bytes
    /// (``ClipboardSnapshotPolicy/shouldSkipBeforeReading(uti:)``).
    public func inlineName(for type: TypeDescriptor) -> String? {
        guard let uti = type.appleUTI, !ClipboardSnapshotPolicy.shouldSkipBeforeReading(uti: uti) else { return nil }
        return uti
    }

    /// The preferred filename extension of `type`'s pasteboard type.
    public func filenameExtension(for type: TypeDescriptor) -> String? {
        type.appleUTI.flatMap { UTType($0)?.preferredFilenameExtension }
    }
}
