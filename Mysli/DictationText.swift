import Foundation

enum DictationText {
    case final(PasteText)
    case prose(PasteText)

    private static let fillers: Set<String> = ["um", "uh", "erm", "hmm"]
    private static let terminalPunctuation: Set<Character> = Set(".,;:!?。！？…‥．；：")
    private static let closingDelimiters: Set<Character> = Set("\"'”’»›)]}」』】）］｝〉》〕〗〙〛")

    private static let shellCommands: Set<String> = [
        "git", "rm", "mv", "cp", "cd", "ls", "printf",
        "wget", "ssh", "sudo", "npm", "pnpm", "swiftc", "xcodebuild", "xcrun",
        "docker", "kubectl", "chmod", "mkdir", "rg", "gh", "jq", "tmux", "workmux"
    ]

    /// A command whose name can also start a normal sentence, such as "Go ahead and merge it". It needs a second sign.
    private struct WordCommand {
        var subcommands: Set<String> = []
        /// A package name and other plain words can follow the subcommand.
        var takesPlainArguments = false
        var readsFile = false
    }

    private static let wordCommands: [String: WordCommand] = [
        "go": .init(subcommands: ["build", "test", "run", "mod", "get", "fmt", "vet", "install", "generate", "env", "version"]),
        "make": .init(subcommands: ["all", "build", "test", "clean", "install", "run", "check", "lint", "format", "deploy", "release"]),
        "swift": .init(subcommands: ["build", "test", "run", "package"], readsFile: true),
        "brew": .init(subcommands: ["install", "uninstall", "update", "upgrade", "list", "search", "info", "services", "tap", "cleanup"],
                      takesPlainArguments: true),
        "cargo": .init(subcommands: ["build", "test", "run", "check", "clippy", "fmt", "add", "install", "doc", "bench", "publish", "update", "new"],
                       takesPlainArguments: true),
        "yarn": .init(subcommands: ["install", "add", "remove", "build", "test", "run", "dev", "start", "lint"], takesPlainArguments: true),
        "cat": .init(readsFile: true), "node": .init(readsFile: true), "python": .init(readsFile: true),
        "python3": .init(readsFile: true), "curl": .init(readsFile: true),
        "find": .init(), "echo": .init(), "export": .init(), "env": .init()
    ]

    private enum CommandSign: String, PublicLogValue {
        case name = "command name", assignment, path, flag, shellOperator = "operator", subcommand, file, quote
        var description: String { rawValue }
    }

    private static let proseStarts: Set<String> = [
        "i", "we", "you", "he", "she", "it", "they", "the", "a", "an", "this",
        "that", "these", "those", "my", "our", "your", "his", "her", "their", "its",
        "please", "hello", "hi", "hey", "thanks", "thank", "what", "why", "how",
        "when", "where", "who", "which", "is", "are", "was", "were", "can", "could",
        "would", "should", "will", "do", "does", "did", "has", "have", "had",
        "let", "lets", "maybe", "yes", "no", "not", "ok", "okay", "sure",
        "sounds", "looks", "seems", "feels", "makes", "good", "great", "nice",
        "happy", "sorry", "see", "talk", "meet", "meeting", "version", "notes",
        "check", "send", "sent", "open", "read", "write", "wrote", "review",
        "update", "updated", "save", "share", "attach", "attached", "need", "needs",
        "want", "wants", "run", "delete", "ignore"
    ]

    private static let proseStopwords: Set<String> = [
        "a", "an", "the", "to", "for", "from", "with", "without", "into", "onto",
        "before", "after", "about", "between", "during", "until", "because",
        "is", "are", "was", "were", "will", "would", "should", "could", "has", "have", "had",
        "and", "or", "but", "so", "at", "in", "on", "of", "by", "my", "our", "your"
    ]

    private static let cliSubcommands: Set<String> = [
        "deploy", "build", "init", "install", "uninstall", "serve", "lint",
        "compile", "bundle", "publish", "release", "migrate", "status", "sync",
        "exec", "apply", "logs", "config", "auth"
    ]

    var text: PasteText {
        switch self {
        case .final(let text), .prose(let text): return text
        }
    }

    static func local(_ heard: String, knownWords: KnownWordsList, spokenFormatting: Bool = true) -> Self? {
        let safe = String(String.UnicodeScalarView(heard.unicodeScalars.map {
            $0.properties.generalCategory == .control ? Unicode.Scalar(" ") : $0
        }))
        let formatted = spokenFormatting ? DictationFormatting.apply(safe) : (text: safe, hasCommands: false)
        let shell = removeShellFillers(safe)
        if let sign = commandSign(shell, hasFormatting: formatted.hasCommands, isEnglish: spokenFormatting) {
            Log.dictation.info("Kept the text as a shell command: \(sign)")
            return PasteText(shell).map(Self.final)
        }
        let corrector = knownWords.corrector
        let corrected = formatted.text.components(separatedBy: "\n")
            .map { corrector.correct($0).text }.joined(separator: "\n")
        guard let text = PasteText(cleanProse(corrected, isEnglish: spokenFormatting)) else { return nil }
        return text.value.rangeOfCharacter(from: .alphanumerics) == nil ? .final(text) : .prose(text)
    }

    static func accept(_ output: String, baseline: PasteText, isEnglish: Bool = true) -> PasteText? {
        guard !PasteText.containsUnsafeControls(output) else { return nil }
        let source = baseline.value
        var candidate = output.replacingOccurrences(of: "\r\n", with: "\n")
        if !source.contains("\n") { candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines) }
        let cleaned = cleanProse(candidate, isEnglish: isEnglish)
        let sourceLines = source.components(separatedBy: "\n")
        let resultLines = cleaned.components(separatedBy: "\n")
        guard sourceLines.count == resultLines.count else { return nil }
        let sourceWords = Set(words(source))
        for (before, after) in zip(sourceLines, resultLines) {
            let lineWords = Set(words(before))
            guard !words(after).contains(where: { sourceWords.contains($0) && !lineWords.contains($0) }),
                  acceptsLine(after, source: before),
                  DictationMeaning.isKept(in: after, from: before, isEnglish: isEnglish) else { return nil }
        }
        return PasteText(cleaned)
    }

    private static func acceptsLine(_ cleaned: String, source: String) -> Bool {
        let before = words(source)
        let after = words(cleaned)
        if before.isEmpty { return cleaned == source }
        guard !after.isEmpty,
              after.count * 3 >= before.count,
              after.count <= (before.count * 3) / 2 + 1,
              cleaned.count * 5 >= source.count,
              cleaned.count <= source.count * 2 + 16 else { return false }
        var remaining = before.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }
        var shared = 0
        for word in after where remaining[word, default: 0] > 0 {
            remaining[word, default: 0] -= 1
            shared += 1
        }
        return shared * 3 >= before.count && shared * 10 >= after.count * 7
    }

    /// Nil for prose.
    private static func commandSign(_ text: String, hasFormatting: Bool, isEnglish: Bool) -> CommandSign? {
        let tokens = text.split(whereSeparator: \.isWhitespace)
        guard let first = tokens.first else { return nil }
        let executable = first.lowercased()
        if shellCommands.contains(executable) { return .name }
        if isPathExecutable(first) { return .path }
        if isEnvAssignment(first) { return .assignment }
        if let command = wordCommands[executable] {
            let sign = secondSign(of: command, name: executable, in: text, arguments: tokens.dropFirst())
            if sign == nil { Log.dictation.info("A command name without a second sign, so the text is prose") }
            return sign
        }
        if hasFormatting { return nil }
        let openingWord = executable
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“‘(["))
            .split(whereSeparator: { $0 == "'" || $0 == "’" })
            .first.map(String.init) ?? executable
        if proseStarts.contains(openingWord) { return nil }
        if text.contains(where: { "`|<>\\".contains($0) }) || text.contains(" && ") || text.contains(" || ") {
            return .shellOperator
        }
        guard isCommandIdentifier(first) else { return nil }
        let arguments = tokens.dropFirst()
        guard !arguments.isEmpty else { return nil }
        let hasProsePunctuation = text.contains(where: { ",?!:;\"“”".contains($0) }) || text.hasSuffix(".")
        if !hasProsePunctuation, arguments.contains(where: { isCLIFlag($0) || isEnvAssignment($0) || isPathExecutable($0) }) {
            return .flag
        }
        guard isEnglish, !hasProsePunctuation,
              !tokens.contains(where: { proseStopwords.contains($0.lowercased()) }) else {
            return nil
        }
        if let subcommand = arguments.first?.lowercased(), cliSubcommands.contains(subcommand) {
            return .subcommand
        }
        let looksLikeTool = first.first?.isLowercase == true || first.dropFirst().contains(where: \.isUppercase) || arguments.count == 1
        return looksLikeTool && arguments.contains(where: isFileArgument) ? .file : nil
    }

    private static func secondSign(of command: WordCommand, name: String, in text: String,
                                   arguments: ArraySlice<Substring>) -> CommandSign? {
        guard let first = arguments.first else { return nil }
        if text.contains("`") || text.contains("\\")
            || arguments.contains(where: { ["|", "||", "&&", ">", ">>", "<"].contains($0) }) { return .shellOperator }
        if arguments.contains(where: isCLIFlag) { return .flag }
        if arguments.contains(where: isEnvAssignment) { return .assignment }
        if name == "echo", arguments.count == 1,
           !["that", "this", "it"].contains(first.lowercased().trimmingCharacters(in: .punctuationCharacters)) { return .name }

        // The other signs also occur in sentences.
        let quoted = DictationQuotes.ranges(in: text)
        let unquoted = arguments.filter { token in
            !quoted.contains(where: { $0.overlaps(token.startIndex..<token.endIndex) })
        }
        guard !unquoted.contains(where: { proseStopwords.contains($0.lowercased()) || endsSentencePart($0) }) else { return nil }
        if name == "echo" { return quoted.isEmpty ? nil : .quote }
        if isPathExecutable(first) || first == "." || first == ".." { return .path }
        if command.readsFile, isFileArgument(first) { return .file }
        guard command.subcommands.contains(first.lowercased()) else { return nil }
        let isTechnical = arguments.dropFirst().allSatisfy { argument in
            argument.contains(where: { "./:@".contains($0) || $0.isNumber })
                || command.subcommands.contains(argument.lowercased())
                || cliSubcommands.contains(argument.lowercased())
                || argument.lowercased() == "tidy"
        }
        return command.takesPlainArguments || isTechnical ? .subcommand : nil
    }

    private static func endsSentencePart(_ token: Substring) -> Bool {
        guard let last = token.last else { return false }
        // "." and "./..." are paths.
        if last == "." { return !token.hasSuffix("...") && !token.allSatisfy { $0 == "." } }
        return ",?!:;".contains(last)
    }

    private static func isPathExecutable(_ token: Substring) -> Bool {
        guard token.count > 1 else { return false }
        return token.hasPrefix("/") || token.hasPrefix("./") || token.hasPrefix("../") || token.hasPrefix("~/")
    }

    private static func isEnvAssignment(_ token: Substring) -> Bool {
        guard let equals = token.firstIndex(of: "="), equals > token.startIndex,
              token.index(after: equals) < token.endIndex else { return false }
        let name = token[..<equals]
        guard let first = name.first, first.isASCII && (first.isLetter || first == "_") else { return false }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    private static func isCommandIdentifier(_ token: Substring) -> Bool {
        guard let first = token.first, first.isASCII && first.isLetter else { return false }
        return token.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    private static func isCLIFlag(_ token: Substring) -> Bool {
        if token.hasPrefix("--") {
            let name = token.dropFirst(2)
            guard let first = name.first, first.isASCII && first.isLetter else { return false }
            let key = name.prefix(while: { $0 != "=" })
            return key.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }
        guard token.hasPrefix("-") else { return false }
        let name = token.dropFirst()
        guard let first = name.first, first.isASCII && first.isLetter else { return false }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    private static func isFileArgument(_ token: Substring) -> Bool {
        guard let dot = token.lastIndex(of: "."), dot > token.startIndex,
              token.index(after: dot) < token.endIndex else { return false }
        let stem = token[..<dot]
        let ext = token[token.index(after: dot)...]
        return (1...12).contains(ext.count)
            && ext.allSatisfy { $0.isASCII && $0.isLetter }
            && stem.contains { $0.isASCII && ($0.isLetter || $0.isNumber) }
            && stem.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-./".contains($0)) }
    }

    private static func words(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for character in text.lowercased() {
            guard character.isLetter || character.isNumber else {
                if !current.isEmpty { result.append(current); current = "" }
                continue
            }
            if isCharacterUnit(character) {
                if !current.isEmpty { result.append(current); current = "" }
                result.append(String(character))
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func isCharacterUnit(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x0E00...0x109F,
             0x1100...0x11FF,
             0x1780...0x17FF, 0x19E0...0x19FF,
             0x2E80...0xA4CF,
             0xA960...0xA97F, 0xAC00...0xD7FF,
             0xF900...0xFAFF,
             0xFF65...0xFF9F,
             0x20000...0x323AF:
            return true
        default:
            return false
        }
    }

    private static func cleanProse(_ text: String, isEnglish: Bool) -> String {
        var result = text.components(separatedBy: "\n").map { cleanLine($0, isEnglish: isEnglish) }.joined(separator: "\n")
        guard !result.isEmpty, result.last != "\n" else { return result }
        if let last = result.last(where: { !closingDelimiters.contains($0) }),
           terminalPunctuation.contains(last) {
            return result
        }
        result += "."
        return result
    }

    private static func cleanLine(_ text: String, isEnglish: Bool) -> String {
        let quoted = DictationQuotes.ranges(in: text)
        let punctuation = CharacterSet(charactersIn: ",.!?")
        let tokens = text.split(whereSeparator: \.isWhitespace).filter { token in
            !isEnglish
                || quoted.contains(where: { $0.overlaps(token.startIndex..<token.endIndex) })
                || !fillers.contains(token.lowercased().trimmingCharacters(in: punctuation))
        }
        var kept: [Substring] = []
        for token in tokens {
            if isEnglish, let previous = kept.last, previous.lowercased() == token.lowercased(),
               isStutter(token.lowercased().trimmingCharacters(in: punctuation)),
               !quoted.contains(where: { $0.overlaps(token.startIndex..<token.endIndex) }) { continue }
            kept.append(token)
        }
        var result = kept.joined(separator: " ")
        guard let first = result.first else { return "" }
        if first.isLowercase { result.replaceSubrange(result.startIndex...result.startIndex, with: first.uppercased()) }
        return result
    }

    /// "555 555 1234", "he had had enough" and "I know that that works" repeat a word on purpose.
    private static func isStutter(_ repeated: String) -> Bool {
        repeated != "had" && repeated != "that" && !DictationMeaning.isNumber(repeated)
    }

    private static func removeShellFillers(_ text: String) -> String {
        var tokens: [String] = []
        var token = ""
        var quote: Character?
        var escaped = false
        for character in text {
            if escaped { token.append(character); escaped = false; continue }
            if character == "\\" { token.append(character); escaped = true; continue }
            if let current = quote {
                token.append(character)
                if character == current { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
                token.append(character)
            } else if character.isWhitespace {
                if !token.isEmpty { tokens.append(token); token = "" }
            } else { token.append(character) }
        }
        if !token.isEmpty { tokens.append(token) }
        let fillerPunctuation = CharacterSet(charactersIn: ",")
        return tokens.filter {
            !fillers.contains($0.lowercased().trimmingCharacters(in: fillerPunctuation))
        }.joined(separator: " ")
    }
}
