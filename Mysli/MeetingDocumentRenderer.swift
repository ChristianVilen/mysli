import AppKit

/// A rendered transcript together with the character range of each timestamped spoken line.
struct RenderedTranscript {
    struct LineRange: Equatable {
        let seconds: TimeInterval
        let range: NSRange
    }

    let text: NSAttributedString
    let lines: [LineRange]

    /// The character range of the nearest spoken line at or before `target`.
    /// When all spoken lines start after `target`, falls back to the first spoken line.
    static func lineRange(atOrBefore target: TimeInterval, in lines: [LineRange]) -> NSRange? {
        guard !lines.isEmpty else { return nil }
        var best: LineRange?
        for line in lines where line.seconds <= target {
            if let current = best {
                if line.seconds > current.seconds { best = line }
            } else {
                best = line
            }
        }
        return (best ?? lines.first)?.range
    }
}

/// Turns a parsed summary, transcript, or failure reason into text for a read-only `NSTextView`. It uses system
/// fonts and dynamic colours, so light and dark mode and Increase Contrast work.
@MainActor
enum MeetingDocumentRenderer {
    private typealias Colors = MeetingControlsPanel.Colors

    private static let bodySize: CGFloat = 14
    /// The space after a paragraph of the summary.
    private static let paragraphGap: CGFloat = 8
    private static let listIndent: CGFloat = 22
    private static let actionIndent: CGFloat = 26
    private static let transcriptSmall: CGFloat = 11.5

    // MARK: Summary

    static func summary(_ page: SummaryPage, title: String) -> NSAttributedString {
        let text = NSMutableAttributedString()
        text.append(summaryTitle(page.title ?? title))
        for block in page.blocks {
            switch block {
            case .heading(let heading):
                text.append(sectionHeading(heading))
            case .paragraph(let body):
                text.append(paragraph(body, font: .systemFont(ofSize: bodySize), style: style()))
            case .bullet(let item, let level):
                text.append(bullet(item, level: level))
            case .action(let done, let owner, let task):
                text.append(action(done: done, owner: owner, task: task))
            }
        }
        return text
    }

    /// The summary column of a meeting without a summary: its title and a short message.
    static func summaryMessage(_ message: String, title: String) -> NSAttributedString {
        let text = NSMutableAttributedString()
        text.append(summaryTitle(title))
        text.append(paragraph(message, font: .systemFont(ofSize: bodySize), color: .secondaryLabelColor,
                              style: style(before: 10), markdown: false))
        return text
    }

    /// `reason` below the meeting's title. Each line shows as written, without Markdown, because
    /// `error.md` is plain text that can hold tool output.
    static func failure(_ reason: FailureReason, title: String) -> NSAttributedString {
        let text = NSMutableAttributedString()
        text.append(summaryTitle(title))
        if let heading = reason.heading { text.append(sectionHeading(heading, markdown: false)) }
        let font = NSFont.systemFont(ofSize: bodySize)
        if let date = reason.date {
            text.append(plain(date, font: font, color: .secondaryLabelColor, style: style(after: 10)))
        }
        var before: CGFloat = 0
        for line in reason.lines {
            if line.isEmpty {
                before = paragraphGap
            } else {
                text.append(plain(line, font: font, color: .labelColor, style: style(before: before, after: 0)))
                before = 0
            }
        }
        return text
    }

    private static func summaryTitle(_ title: String) -> NSAttributedString {
        paragraph(title, font: .systemFont(ofSize: 26, weight: .bold), style: style(lineSpacing: 2, after: 4))
    }

    /// A `##` heading of the summary.
    private static func sectionHeading(_ heading: String, markdown: Bool = true) -> NSAttributedString {
        paragraph(heading, font: .systemFont(ofSize: 17, weight: .semibold), style: style(before: 14, after: 6),
                  markdown: markdown)
    }

    private static func bullet(_ item: String, level: Int) -> NSAttributedString {
        var mark = level.isMultiple(of: 2) ? "•" : "◦"
        var body = item[...]
        if let numbered = item.wholeMatch(of: /(\d{1,9}[.)])[ \t]+(.+)/) {
            mark = String(numbered.1)
            body = numbered.2
        }
        let start = listIndent * CGFloat(level)
        let line = NSMutableAttributedString(string: mark + "\t", attributes: [
            .font: NSFont.systemFont(ofSize: bodySize), .foregroundColor: NSColor.secondaryLabelColor,
        ])
        line.append(inline(String(body), font: .systemFont(ofSize: bodySize), color: .labelColor))
        line.append(NSAttributedString(string: "\n"))
        line.addAttribute(.paragraphStyle, value: style(after: 5, first: start, indent: start + listIndent),
                          range: NSRange(location: 0, length: line.length))
        return line
    }

    /// The box is a picture in the text, so a click cannot tick it.
    private static func action(done: Bool, owner: String?, task: String) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: bodySize)
        let color: NSColor = done ? .secondaryLabelColor : .labelColor
        let line = NSMutableAttributedString()
        if let box = checkBox(done: done, font: font) { line.append(box) }
        line.append(NSAttributedString(string: "\t"))
        if let owner {
            line.append(inline(owner + ":", font: .systemFont(ofSize: bodySize, weight: .semibold), color: color))
            line.append(NSAttributedString(string: " ", attributes: [.font: font]))
        }
        line.append(inline(task, font: font, color: color))
        line.append(NSAttributedString(string: "\n"))
        line.addAttribute(.paragraphStyle, value: style(after: 6, indent: actionIndent),
                          range: NSRange(location: 0, length: line.length))
        return line
    }

    private static func checkBox(done: Bool, font: NSFont) -> NSAttributedString? {
        let colors: [NSColor] = done ? [.white, .controlAccentColor] : [.secondaryLabelColor]
        guard let image = NSImage(systemSymbolName: done ? "checkmark.square.fill" : "square", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: colors))) else { return nil }
        image.accessibilityDescription = done ? "Done" : "Not done"
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = NSRect(x: 0, y: (font.capHeight - image.size.height) / 2,
                                   width: image.size.width, height: image.size.height)
        return NSAttributedString(attachment: attachment)
    }

    // MARK: Transcript

    /// The title is not repeated: the window shows it.
    static func transcript(_ page: TranscriptPage) -> NSAttributedString {
        renderedTranscript(page).text
    }

    /// Renders `page` and records the character range of each spoken line for timestamp navigation.
    static func renderedTranscript(_ page: TranscriptPage) -> RenderedTranscript {
        let text = NSMutableAttributedString()
        var lines: [RenderedTranscript.LineRange] = []
        let header = [page.duration.map { "Duration: \($0)" }].compactMap { $0 } + page.notes
        for line in header {
            text.append(plain(line, font: .systemFont(ofSize: transcriptSmall), color: .secondaryLabelColor,
                              style: style(lineSpacing: 2, after: 4)))
        }
        if let legend = page.legend {
            text.append(plain(legend, font: .systemFont(ofSize: 10.5), color: .secondaryLabelColor,
                              style: style(lineSpacing: 1, before: 2, after: 4)))
        }
        for entry in page.entries {
            switch entry {
            case .speech(let line):
                let start = text.length
                let rendered = speech(line)
                text.append(rendered)
                if let seconds = line.seconds {
                    let length = max(0, rendered.length - 1)
                    lines.append(RenderedTranscript.LineRange(seconds: seconds, range: NSRange(location: start, length: length)))
                }
            case .text(let body):
                text.append(plain(body, font: .systemFont(ofSize: MeetingControlsPanel.Layout.textSize),
                                  color: .secondaryLabelColor, style: style(lineSpacing: 3, before: 12, after: 0)))
            }
        }
        if let note = page.correctionNote {
            text.append(plain(note, font: .systemFont(ofSize: 11), color: .secondaryLabelColor,
                              style: style(lineSpacing: 2, before: 16, after: 0)))
        }
        return RenderedTranscript(text: text, lines: lines)
    }

    private static func speech(_ line: TranscriptPage.Line) -> NSAttributedString {
        let heading = style(lineSpacing: 0, before: 12, after: 2)
        let text = NSMutableAttributedString(string: line.time + "  ", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: transcriptSmall, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: heading,
        ])
        text.append(NSAttributedString(string: line.speaker + (line.language.map { " · \($0)" } ?? "") + "\n", attributes: [
            .font: NSFont.systemFont(ofSize: transcriptSmall, weight: .semibold),
            .foregroundColor: line.isMicrophone ? Colors.me : Colors.them, .paragraphStyle: heading,
        ]))
        text.append(plain(line.text, font: .systemFont(ofSize: MeetingControlsPanel.Layout.textSize), color: .labelColor,
                          style: style(lineSpacing: 3, after: 0)))
        return text
    }

    // MARK: Messages and parts

    /// A short message in place of a document, for example when its file is missing.
    static func message(_ message: String) -> NSAttributedString {
        plain(message, font: .systemFont(ofSize: MeetingControlsPanel.Layout.textSize), color: .secondaryLabelColor,
              style: style(lineSpacing: 3, before: 4, after: 0))
    }

    private static func plain(_ string: String, font: NSFont, color: NSColor, style: NSParagraphStyle) -> NSAttributedString {
        NSAttributedString(string: string + "\n", attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    private static func paragraph(_ string: String, font: NSFont, color: NSColor = .labelColor,
                                  style: NSParagraphStyle, markdown: Bool = true) -> NSAttributedString {
        guard markdown else { return plain(string, font: font, color: color, style: style) }
        let text = inline(string, font: font, color: color)
        text.append(NSAttributedString(string: "\n", attributes: [.font: font]))
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        return text
    }

    private static func style(lineSpacing: CGFloat = 4, before: CGFloat = 0, after: CGFloat = paragraphGap,
                              first: CGFloat = 0, indent: CGFloat = 0) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.paragraphSpacingBefore = before
        style.paragraphSpacing = after
        style.firstLineHeadIndent = first
        style.headIndent = indent
        if indent > 0 { style.tabStops = [NSTextTab(textAlignment: .left, location: indent)] }
        return style
    }

    /// Bold, italic, code, strikethrough, and web links of one line of Markdown. Backslash escapes
    /// lose their backslash. Text that is not valid Markdown stays as written.
    static func inline(_ markdown: String, font: NSFont, color: NSColor) -> NSMutableAttributedString {
        guard let parsed = try? AttributedString(
            markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return NSMutableAttributedString(string: markdown, attributes: [.font: font, .foregroundColor: color])
        }
        let text = NSMutableAttributedString()
        for run in parsed.runs {
            let intent = run.inlinePresentationIntent ?? []
            var runFont = intent.contains(.code)
                ? NSFont.monospacedSystemFont(ofSize: font.pointSize * 0.92, weight: .regular) : font
            var traits: NSFontDescriptor.SymbolicTraits = []
            if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
            if intent.contains(.emphasized) { traits.insert(.italic) }
            if !traits.isEmpty {
                let descriptor = runFont.fontDescriptor.withSymbolicTraits(runFont.fontDescriptor.symbolicTraits.union(traits))
                runFont = NSFont(descriptor: descriptor, size: runFont.pointSize) ?? runFont
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: runFont, .foregroundColor: color]
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            // Other schemes stay plain text: a click must not open a file or an app from a summary.
            if let link = run.link, ["http", "https", "mailto"].contains(link.scheme?.lowercased()) {
                attributes[.link] = link
            }
            text.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        return text
    }
}
