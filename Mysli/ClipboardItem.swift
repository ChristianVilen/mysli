import CoreGraphics
import Foundation

/// What was on the pasteboard: plain text (with optional rich flavors), or
/// an image.
enum ClipboardItemKind: Equatable {
    case text(plain: String, rtf: Data?, html: Data?)
    case image(png: Data, pixelSize: CGSize)
}

/// One recorded clipboard entry. Pure value type: no AppKit, no pasteboard
/// access. `contentHash` is the dedupe key `ClipboardHistory` matches on; it
/// comes from `ContentHash`, which `ImageStore` also uses, so a screenshot
/// and its history row agree on identity.
struct ClipboardItem: Equatable {
    let kind: ClipboardItemKind
    let contentHash: String
    let copiedAt: Date

    /// Private: the `text`/`image` factories below are the only way to
    /// build an item, so hash, `previewLabel`, and text counts can never
    /// drift out of sync with `kind`.
    private init(kind: ClipboardItemKind, contentHash: String, copiedAt: Date,
                 previewLines: [String], characterCount: Int, lineCount: Int) {
        self.kind = kind
        self.contentHash = contentHash
        self.copiedAt = copiedAt
        self.previewLines = previewLines
        self.previewLabel = previewLines.joined(separator: " ")
        self.characterCount = characterCount
        self.lineCount = lineCount
    }

    /// The text of the panel row, cut at the line breaks of the copied text
    /// so a row can mark each break; length-capped. "Image WIDTH×HEIGHT" for
    /// images. Built once, up front, by the factory methods below, never
    /// recomputed on read, since the search filter reads `previewLabel` for
    /// every item on every keystroke, and a multi-megabyte paste is too
    /// expensive to re-scan that often.
    let previewLines: [String]

    /// `previewLines` joined into one line with spaces.
    let previewLabel: String

    /// Full character and line counts for text items (0 for images), computed
    /// once at creation so the preview pane never scans a multi-megabyte paste
    /// on the main thread when arrowing through history.
    let characterCount: Int
    let lineCount: Int

    /// True only for text carrying an RTF or HTML flavor. Decides whether
    /// pasting shows the "with/without formatting" chooser.
    var hasRichFlavors: Bool {
        switch kind {
        case .text(_, let rtf, let html):
            return rtf != nil || html != nil
        case .image:
            return false
        }
    }

    var isImage: Bool {
        if case .image = kind { return true }
        return false
    }

    /// Total payload byte count: UTF-8 plain text plus optional RTF and HTML
    /// data for text, or PNG bytes for images. Feeds `ClipboardHistory`'s
    /// byte budget.
    var byteCost: Int {
        switch kind {
        case .text(let plain, let rtf, let html):
            return plain.utf8.count + (rtf?.count ?? 0) + (html?.count ?? 0)
        case .image(let png, _):
            return png.count
        }
    }
}

extension ClipboardItem {
    /// How much of the raw text we look at before collapsing whitespace.
    /// Bounded so a multi-megabyte paste doesn't get fully scanned just to
    /// build a one-line preview.
    private static let previewSourceBudget = 2_000

    /// Final preview label length cap. The search filter matches against
    /// this capped label, so only the first ~500 characters of a very long
    /// paste are searchable — accepted v1 trade-off.
    private static let previewLabelMaxLength = 500

    /// Stand-in label for text that is non-empty but collapses to nothing
    /// printable (e.g. thousands of newlines before any visible text falls
    /// outside `previewSourceBudget`).
    private static let whitespaceOnlyLabel = "(whitespace)"

    /// Builds a text item, computing its content hash from the plain-text
    /// UTF-8 bytes and its preview label and counts once, up front.
    static func text(plain: String, rtf: Data? = nil, html: Data? = nil, copiedAt: Date) -> ClipboardItem {
        var lineCount = 0
        plain.enumerateLines { _, _ in lineCount += 1 }
        return ClipboardItem(
            kind: .text(plain: plain, rtf: rtf, html: html),
            contentHash: ContentHash.of(utf8: plain),
            copiedAt: copiedAt,
            previewLines: previewLines(of: plain),
            characterCount: plain.count,
            lineCount: lineCount
        )
    }

    /// Builds an image item, computing its content hash from the PNG bytes.
    static func image(png: Data, pixelSize: CGSize, copiedAt: Date) -> ClipboardItem {
        ClipboardItem(
            kind: .image(png: png, pixelSize: pixelSize),
            contentHash: ContentHash.of(png),
            copiedAt: copiedAt,
            previewLines: ["Image \(Int(pixelSize.width))×\(Int(pixelSize.height))"],
            characterCount: 0,
            lineCount: 0
        )
    }

    /// Looks at a bounded prefix of `text` first (cheap even for a huge
    /// paste), then cuts it at line breaks, collapses whitespace inside each
    /// line and drops empty lines. The cap counts each break as the one
    /// space that joins the lines in `previewLabel`. Falls back to a
    /// placeholder when nothing is left but `text` itself was non-empty, so
    /// the row never shows a blank label for real content.
    private static func previewLines(of text: String) -> [String] {
        let lines = String(text.prefix(previewSourceBudget))
            .components(separatedBy: .newlines)
            .map { $0.components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ") }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else {
            return [text.isEmpty ? "" : whitespaceOnlyLabel]
        }
        return lines.joined(separator: "\n").prefix(previewLabelMaxLength)
            .split(separator: "\n").map(String.init)
    }
}
