import Foundation

/// Pure, deterministic converter between Confluence XHTML storage format and Markdown.
/// Protects fenced code blocks and inline code spans from tag stripping, entity double-decoding,
/// and inline emphasis rewriting.
enum ConfluenceStorageConverter {
    private static let commentRegex = regex(#"(?s)<!--.*?-->"#)
    private static let scriptStyleRegex = regex(#"(?is)<(script|style)\b[^>]*>.*?</\1>"#)
    private static let codeMacroRegex = regex(#"(?is)<ac:structured-macro\b[^>]*ac:name\s*=\s*"code"[^>]*>(.*?)</ac:structured-macro>"#)
    private static let codeLangRegex = regex(#"(?is)<ac:parameter\b[^>]*ac:name\s*=\s*"language"[^>]*>(.*?)</ac:parameter>"#)
    private static let cdataRegex = regex(#"(?s)<!\[CDATA\[(.*?)\]\]>"#)
    private static let plainTextBodyRegex = regex(#"(?is)<ac:plain-text-body>(.*?)</ac:plain-text-body>"#)
    private static let inlineCodeTagRegex = regex(#"(?is)<code\b[^>]*>(.*?)</code>"#)
    private static let taskRegex = regex(#"(?is)<ac:task>(.*?)</ac:task>"#)
    private static let taskStatusRegex = regex(#"(?is)<ac:task-status>(.*?)</ac:task-status>"#)
    private static let taskBodyRegex = regex(#"(?is)<ac:task-body>(.*?)</ac:task-body>"#)
    private static let calloutRegex = regex(#"(?is)<ac:structured-macro\b[^>]*ac:name\s*=\s*"(info|note|tip|warning)"[^>]*>(.*?)</ac:structured-macro>"#)
    private static let richTextBodyRegex = regex(#"(?is)<ac:rich-text-body>(.*?)</ac:rich-text-body>"#)
    private static let tableRegex = regex(#"(?is)<table\b[^>]*>(.*?)</table>"#)
    private static let tableRowRegex = regex(#"(?is)<tr\b[^>]*>(.*?)</tr>"#)
    private static let tableCellRegex = regex(#"(?is)<t[hd]\b[^>]*>(.*?)</t[hd]>"#)
    private static let orderedListRegex = regex(#"(?is)<ol\b[^>]*>(.*?)</ol>"#)
    private static let unorderedListRegex = regex(#"(?is)<ul\b[^>]*>(.*?)</ul>"#)
    private static let listItemRegex = regex(#"(?is)<li\b[^>]*>(.*?)</li>"#)
    private static let headingRegexes = (1...6).map { level in
        (level, regex(#"(?is)<h\#(level)\b[^>]*>(.*?)</h\#(level)>"#))
    }
    private static let blockquoteRegex = regex(#"(?is)<blockquote\b[^>]*>(.*?)</blockquote>"#)
    private static let linkRegex = regex(#"(?is)<a\b[^>]*href\s*=\s*"([^"]*)"[^>]*>(.*?)</a>"#)
    private static let boldRegex = regex(#"(?is)<(strong|b)\b[^>]*>(.*?)</\1>"#)
    private static let italicRegex = regex(#"(?is)<(em|i)\b[^>]*>(.*?)</\1>"#)
    private static let strikeRegex = regex(#"(?is)<(del|s)\b[^>]*>(.*?)</\1>"#)
    private static let hrRegex = regex(#"(?is)<hr\b[^>]*/?>"#)
    private static let brRegex = regex(#"(?is)<br\b[^>]*/?>"#)
    private static let closeBlockRegex = regex(#"(?is)</(p|div)>"#)
    private static let openBlockRegex = regex(#"(?is)<(p|div)\b[^>]*>"#)
    private static let anyTagRegex = regex(#"(?s)<[^>]+>"#)
    private static let decimalEntityRegex = regex(#"&#(\d+);"#)
    private static let hexEntityRegex = regex(#"&#x([0-9a-fA-F]+);"#)
    private static let mdInlineCodeRegex = regex(#"`([^`]+)`"#)
    private static let mdBoldRegex = regex(#"\*\*([^\*]+)\*\*"#)
    private static let mdItalicRegex = regex(#"(?<!\*)\*([^\*]+)\*(?!\*)"#)
    private static let mdStrikeRegex = regex(#"~~([^~]+)~~"#)
    private static let mdLinkRegex = regex(#"\[([^\]]+)\]\((https?://[^\)]+)\)"#)

    static func storageHTMLToMarkdown(_ html: String) -> String {
        var text = html
        var protectedSpans: [String] = []

        func protect(_ literal: String) -> String {
            let token = "\u{E000}MYSLI_SPAN_\(protectedSpans.count)\u{E001}"
            protectedSpans.append(literal)
            return token
        }

        text = replacing(text, regex: commentRegex, with: "")
        text = replacing(text, regex: scriptStyleRegex, with: "")

        // Protect code macros and inline <code> before tag stripping and entity decoding
        // so angle brackets like `<T>` or `a < b && c > d` inside code are preserved verbatim.
        text = replacingMatches(text, regex: codeMacroRegex) { groups in
            let inner = groups[1]
            let lang = firstCapture(inner, regex: codeLangRegex) ?? ""
            let body: String
            if let cdata = firstCapture(inner, regex: cdataRegex) {
                body = cdata
            } else if let plain = firstCapture(inner, regex: plainTextBodyRegex) {
                body = decodeEntities(plain)
            } else {
                body = ""
            }
            return "\n\n" + protect("```\(lang.trimmingCharacters(in: .whitespacesAndNewlines))\n\(body)\n```") + "\n\n"
        }
        text = replacingMatches(text, regex: inlineCodeTagRegex) { groups in
            let code = decodeEntities(stripRemainingTags(groups[1]))
            return protect("`\(code)`")
        }

        text = convertTaskItems(text, protect: protect)
        text = convertCalloutMacros(text)
        text = convertTables(text, protect: protect)
        text = convertLists(text)

        for (level, headingRegex) in headingRegexes {
            let hashes = String(repeating: "#", count: level)
            text = replacingMatches(text, regex: headingRegex) { groups in
                let inner = stripRemainingTags(groups[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                return inner.isEmpty ? "" : "\n\n\(hashes) \(inner)\n\n"
            }
        }

        text = replacingMatches(text, regex: blockquoteRegex) { groups in
            let inner = storageHTMLToMarkdown(groups[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty else { return "" }
            let quoted = inner.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
            return "\n\n\(quoted)\n\n"
        }

        text = replacingMatches(text, regex: linkRegex) { groups in
            let href = decodeEntities(groups[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let label = decodeEntities(stripRemainingTags(groups[2])).trimmingCharacters(in: .whitespacesAndNewlines)
            if href.isEmpty { return protect(label) }
            return protect("[\(label.isEmpty ? href : label)](\(href))")
        }

        text = replacingMatches(text, regex: boldRegex) { "**\($0[2])**" }
        text = replacingMatches(text, regex: italicRegex) { "*\($0[2])*" }
        text = replacingMatches(text, regex: strikeRegex) { "~~\($0[2])~~" }

        text = replacing(text, regex: hrRegex, with: "\n\n---\n\n")
        text = replacing(text, regex: brRegex, with: "\n")
        text = replacing(text, regex: closeBlockRegex, with: "\n\n")
        text = replacing(text, regex: openBlockRegex, with: "")

        text = stripRemainingTags(text)
        text = decodeEntities(text)
        text = normalizeWhitespace(text)

        for (index, literal) in protectedSpans.enumerated() {
            text = text.replacingOccurrences(of: "\u{E000}MYSLI_SPAN_\(index)\u{E001}", with: literal)
        }
        return text
    }

    static func markdownToStorageHTML(_ markdown: String) -> String {
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var out: [String] = []
        var index = 0

        while index < lines.count {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                index += 1
                continue
            }

            if trimmed.hasPrefix("```") {
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                index += 1
                while index < lines.count {
                    if lines[index].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        index += 1
                        break
                    }
                    codeLines.append(lines[index])
                    index += 1
                }
                let rawCode = codeLines.joined(separator: "\n").replacingOccurrences(of: "]]>", with: "]]]]><![CDATA[>")
                let langParam = language.isEmpty
                    ? ""
                    : "<ac:parameter ac:name=\"language\">\(escapeXML(language))</ac:parameter>"
                out.append("<ac:structured-macro ac:name=\"code\">\(langParam)<ac:plain-text-body><![CDATA[\(rawCode)]]></ac:plain-text-body></ac:structured-macro>")
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                out.append("<hr />")
                index += 1
                continue
            }

            if let heading = MarkdownFrontmatter.parseHeading(trimmed) {
                out.append("<h\(heading.level)>\(inlineMarkdownToHTML(heading.text))</h\(heading.level)>")
                index += 1
                continue
            }

            if trimmed.hasPrefix("- [ ] ") || trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ") {
                var taskItems: [String] = []
                var taskID = 1
                while index < lines.count {
                    let itemLine = lines[index].trimmingCharacters(in: .whitespaces)
                    if itemLine.hasPrefix("- [x] ") || itemLine.hasPrefix("- [X] ") {
                        let body = inlineMarkdownToHTML(String(itemLine.dropFirst(6)))
                        taskItems.append("<ac:task><ac:task-id>\(taskID)</ac:task-id><ac:task-status>complete</ac:task-status><ac:task-body>\(body)</ac:task-body></ac:task>")
                        taskID += 1
                        index += 1
                    } else if itemLine.hasPrefix("- [ ] ") {
                        let body = inlineMarkdownToHTML(String(itemLine.dropFirst(6)))
                        taskItems.append("<ac:task><ac:task-id>\(taskID)</ac:task-id><ac:task-status>incomplete</ac:task-status><ac:task-body>\(body)</ac:task-body></ac:task>")
                        taskID += 1
                        index += 1
                    } else {
                        break
                    }
                }
                out.append("<ac:task-list>\(taskItems.joined())</ac:task-list>")
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                var items: [String] = []
                while index < lines.count {
                    let itemLine = lines[index].trimmingCharacters(in: .whitespaces)
                    if itemLine.hasPrefix("- ") || itemLine.hasPrefix("* ") {
                        items.append("<li>\(inlineMarkdownToHTML(String(itemLine.dropFirst(2))))</li>")
                        index += 1
                    } else {
                        break
                    }
                }
                out.append("<ul>\(items.joined())</ul>")
                continue
            }

            if MarkdownFrontmatter.stripNumberedListPrefix(trimmed) != nil {
                var items: [String] = []
                while index < lines.count {
                    let itemLine = lines[index].trimmingCharacters(in: .whitespaces)
                    if let body = MarkdownFrontmatter.stripNumberedListPrefix(itemLine) {
                        items.append("<li>\(inlineMarkdownToHTML(body))</li>")
                        index += 1
                    } else {
                        break
                    }
                }
                out.append("<ol>\(items.joined())</ol>")
                continue
            }

            if trimmed.hasPrefix("> ") {
                var quoteLines: [String] = []
                while index < lines.count {
                    let qLine = lines[index].trimmingCharacters(in: .whitespaces)
                    if qLine.hasPrefix("> ") {
                        quoteLines.append(inlineMarkdownToHTML(String(qLine.dropFirst(2))))
                        index += 1
                    } else {
                        break
                    }
                }
                out.append("<blockquote><p>\(quoteLines.joined(separator: "<br />"))</p></blockquote>")
                continue
            }

            out.append("<p>\(inlineMarkdownToHTML(trimmed))</p>")
            index += 1
        }
        return out.joined(separator: "\n")
    }

    static func escapeXML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: Private Helpers

    private static func convertTaskItems(_ html: String, protect: (String) -> String) -> String {
        replacingMatches(html, regex: taskRegex) { groups in
            let inner = groups[1]
            let status = (firstCapture(inner, regex: taskStatusRegex) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let bodyRaw = firstCapture(inner, regex: taskBodyRegex) ?? ""
            let body = decodeEntities(stripRemainingTags(bodyRaw)).trimmingCharacters(in: .whitespacesAndNewlines)
            let mark = status == "complete" ? "x" : " "
            return "\n" + protect("- [\(mark)] \(body)")
        }
    }

    private static func convertCalloutMacros(_ html: String) -> String {
        replacingMatches(html, regex: calloutRegex) { groups in
            let inner = groups[2]
            let bodyRaw = firstCapture(inner, regex: richTextBodyRegex) ?? inner
            let body = storageHTMLToMarkdown(bodyRaw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return "" }
            let quoted = body.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
            return "\n\n\(quoted)\n\n"
        }
    }

    private static func convertTables(_ html: String, protect: (String) -> String) -> String {
        replacingMatches(html, regex: tableRegex) { groups in
            let rowMatches = allMatches(groups[1], regex: tableRowRegex)
            var mdRows: [String] = []
            for (rowIdx, row) in rowMatches.enumerated() {
                let cells = allMatches(row[1], regex: tableCellRegex)
                    .map { decodeEntities(stripRemainingTags($0[1])).trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: "\n", with: " ") }
                guard !cells.isEmpty else { continue }
                mdRows.append("| " + cells.joined(separator: " | ") + " |")
                if rowIdx == 0 {
                    mdRows.append("| " + cells.map { _ in "---" }.joined(separator: " | ") + " |")
                }
            }
            return mdRows.isEmpty ? "" : "\n\n" + protect(mdRows.joined(separator: "\n")) + "\n\n"
        }
    }

    private static func convertLists(_ html: String) -> String {
        func renderList(_ input: String, listRegex: NSRegularExpression, prefix: (Int) -> String) -> String {
            replacingMatches(input, regex: listRegex) { groups in
                let items = allMatches(groups[1], regex: listItemRegex)
                let lines = items.enumerated().map { idx, item -> String in
                    let text = storageHTMLToMarkdown(item[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: "\n", with: " ")
                    return "\(prefix(idx))\(text)"
                }
                return lines.isEmpty ? "" : "\n\n" + lines.joined(separator: "\n") + "\n\n"
            }
        }
        let ordered = renderList(html, listRegex: orderedListRegex) { "\($0 + 1). " }
        return renderList(ordered, listRegex: unorderedListRegex) { _ in "- " }
    }

    private static func inlineMarkdownToHTML(_ text: String) -> String {
        var escaped = escapeXML(text)
        var codeSpans: [String] = []
        escaped = replacingMatches(escaped, regex: mdInlineCodeRegex) { groups in
            let token = "\u{E000}CODE_\(codeSpans.count)\u{E001}"
            codeSpans.append("<code>\(groups[1])</code>")
            return token
        }
        escaped = replacingMatches(escaped, regex: mdBoldRegex) { "<strong>\($0[1])</strong>" }
        escaped = replacingMatches(escaped, regex: mdItalicRegex) { "<em>\($0[1])</em>" }
        escaped = replacingMatches(escaped, regex: mdStrikeRegex) { "<del>\($0[1])</del>" }
        escaped = replacingMatches(escaped, regex: mdLinkRegex) { "<a href=\"\($0[2])\">\($0[1])</a>" }
        for (idx, span) in codeSpans.enumerated() {
            escaped = escaped.replacingOccurrences(of: "\u{E000}CODE_\(idx)\u{E001}", with: span)
        }
        return escaped
    }

    private static func stripRemainingTags(_ text: String) -> String {
        replacing(text, regex: anyTagRegex, with: "")
    }

    private static func decodeEntities(_ text: String) -> String {
        var result = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
        result = replacingMatches(result, regex: decimalEntityRegex) { groups in
            guard let code = UInt32(groups[1]), let scalar = UnicodeScalar(code) else { return groups[0] }
            return String(scalar)
        }
        result = replacingMatches(result, regex: hexEntityRegex) { groups in
            guard let code = UInt32(groups[1], radix: 16), let scalar = UnicodeScalar(code) else { return groups[0] }
            return String(scalar)
        }
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func normalizeWhitespace(_ text: String) -> String {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t")) }
        var collapsed: [String] = []
        var blankRun = 0
        for line in lines {
            if line.isEmpty {
                blankRun += 1
                if blankRun <= 1 && !collapsed.isEmpty { collapsed.append("") }
            } else {
                blankRun = 0
                collapsed.append(line)
            }
        }
        while collapsed.last?.isEmpty == true { collapsed.removeLast() }
        return collapsed.joined(separator: "\n")
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern)
    }

    private static func replacing(_ text: String, regex: NSRegularExpression, with template: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func replacingMatches(_ text: String, regex: NSRegularExpression, transform: ([String]) -> String) -> String {
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = 0
        for match in matches {
            let range = match.range
            if range.location > cursor {
                result += ns.substring(with: NSRange(location: cursor, length: range.location - cursor))
            }
            var groups: [String] = []
            for idx in 0..<match.numberOfRanges {
                let r = match.range(at: idx)
                groups.append(r.location != NSNotFound ? ns.substring(with: r) : "")
            }
            result += transform(groups)
            cursor = range.location + range.length
        }
        if cursor < ns.length { result += ns.substring(from: cursor) }
        return result
    }

    private static func allMatches(_ text: String, regex: NSRegularExpression) -> [[String]] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            (0..<match.numberOfRanges).map { idx in
                let r = match.range(at: idx)
                return r.location != NSNotFound ? ns.substring(with: r) : ""
            }
        }
    }

    private static func firstCapture(_ text: String, regex: NSRegularExpression) -> String? {
        allMatches(text, regex: regex).first.flatMap { $0.count > 1 ? $0[1] : nil }
    }
}
