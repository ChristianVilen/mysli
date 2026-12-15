import Foundation

/// Canonical folded search text with an exact byte-to-UTF-16 offset map and word-boundary metadata.
struct FoldedText: Equatable, Sendable {
    /// Original unfolded text used for display and `NSAttributedString` highlighting.
    let original: String
    /// Folded UTF-8 bytes (NFD decomposed, combining diacritics stripped, lowercased).
    let bytes: [UInt8]
    /// 64-bit ASCII presence bitmask for O(1) candidate rejection before fuzzy alignment.
    let bitmask: UInt64
    /// Maps each folded byte index in `bytes` to the starting UTF-16 offset of its source grapheme in `original`.
    let originalUTF16Indices: [Int]
    /// Maps each folded byte index in `bytes` to the exclusive ending UTF-16 offset of its source grapheme in `original`.
    let originalUTF16EndIndices: [Int]
    /// Fine-grained boundary classification per folded byte for scoring (0 none, 1 camelCase, 2 separator, 3 start).
    let boundaryKinds: [UInt8]

    /// True at folded byte indices that begin a word (start of string, after a separator, or camelCase transition).
    var wordBoundaries: [Bool] {
        boundaryKinds.map { $0 != LauncherTextFolding.BoundaryKind.none }
    }

    init(_ text: String) {
        self = LauncherTextFolding.fold(text)
    }

    init(
        original: String,
        bytes: [UInt8],
        bitmask: UInt64,
        originalUTF16Indices: [Int],
        originalUTF16EndIndices: [Int],
        boundaryKinds: [UInt8]
    ) {
        self.original = original
        self.bytes = bytes
        self.bitmask = bitmask
        self.originalUTF16Indices = originalUTF16Indices
        self.originalUTF16EndIndices = originalUTF16EndIndices
        self.boundaryKinds = boundaryKinds
    }

    var isEmpty: Bool { bytes.isEmpty }
}

/// Folds strings into a canonical search representation so Finnish/accented letters (`ä`/`ö`/`å`)
/// and macOS HFS+/APFS NFD filenames match NFC search-field input with exact UTF-16 highlight offsets.
enum LauncherTextFolding {
    enum BoundaryKind {
        static let none: UInt8 = 0
        static let camelCase: UInt8 = 1
        static let afterSeparator: UInt8 = 2
        static let startOfString: UInt8 = 3
    }

    /// Folds `text` into a `FoldedText` value preserving UTF-16 highlight offsets and word boundaries.
    static func fold(_ text: String) -> FoldedText {
        if text.isEmpty {
            return FoldedText(
                original: text,
                bytes: [],
                bitmask: 0,
                originalUTF16Indices: [],
                originalUTF16EndIndices: [],
                boundaryKinds: []
            )
        }

        if isPureASCII(text) {
            return foldASCII(text)
        }
        return foldUnicode(text)
    }

    /// Returns only the canonical folded string (convenience for keys such as short-prefix buckets)
    /// without allocating UTF-16 offset or boundary metadata arrays.
    static func foldedString(_ text: String) -> String {
        guard !text.isEmpty else { return "" }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)

        if isPureASCII(text) {
            for raw in text.utf8 {
                bytes.append(lowercaseASCII(raw))
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        var idx = text.startIndex
        while idx < text.endIndex {
            let next = text.index(after: idx)
            let slice = text[idx..<next]
            if isPureASCII(slice) {
                for raw in slice.utf8 {
                    bytes.append(lowercaseASCII(raw))
                }
            } else if let folded = foldNonASCIIGrapheme(slice) {
                bytes.append(contentsOf: folded.utf8)
            }
            idx = next
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Returns the bitmask contribution of one folded UTF-8 byte, or 0 for unmapped/non-ASCII bytes.
    /// The bitmask is a necessary condition for matching and never causes false negatives.
    @inline(__always)
    static func bit(for foldedByte: UInt8) -> UInt64 {
        switch foldedByte {
        case 0x61...0x7A: // 'a'...'z' -> bits 0...25
            return UInt64(1) << UInt64(foldedByte - 0x61)
        case 0x30...0x39: // '0'...'9' -> bits 26...35
            return UInt64(1) << UInt64(26 + (foldedByte - 0x30))
        case 0x20...0x2F: // ' '...'/' -> bits 36...51
            return UInt64(1) << UInt64(36 + (foldedByte - 0x20))
        case 0x3A...0x40: // ':'...'@' -> bits 52...58
            return UInt64(1) << UInt64(52 + (foldedByte - 0x3A))
        case 0x5B...0x5F: // '['...'_' -> bits 59...63
            return UInt64(1) << UInt64(59 + (foldedByte - 0x5B))
        default:
            return 0
        }
    }

    // MARK: - Private

    @inline(__always)
    private static func isPureASCII<S: StringProtocol>(_ text: S) -> Bool {
        for byte in text.utf8 where byte >= 0x80 {
            return false
        }
        return true
    }

    @inline(__always)
    private static func isASCIISeparator(_ byte: UInt8) -> Bool {
        switch byte {
        case 0x20, 0x2D, 0x5F, 0x2F, 0x2E: // ' ', '-', '_', '/', '.'
            return true
        default:
            return false
        }
    }

    @inline(__always)
    private static func isASCIIUpper(_ byte: UInt8) -> Bool {
        byte >= 0x41 && byte <= 0x5A
    }

    @inline(__always)
    private static func isASCIILower(_ byte: UInt8) -> Bool {
        byte >= 0x61 && byte <= 0x7A
    }

    @inline(__always)
    private static func lowercaseASCII(_ byte: UInt8) -> UInt8 {
        isASCIIUpper(byte) ? byte &+ 32 : byte
    }

    private static func foldASCII(_ text: String) -> FoldedText {
        if let folded = text.utf8.withContiguousStorageIfAvailable({ buffer in
            foldASCIIBuffer(buffer, original: text)
        }) {
            return folded
        }
        let fallback = Array(text.utf8)
        return fallback.withUnsafeBufferPointer { buffer in
            foldASCIIBuffer(buffer, original: text)
        }
    }

    private static func foldASCIIBuffer(
        _ utf8: UnsafeBufferPointer<UInt8>,
        original text: String
    ) -> FoldedText {
        let count = utf8.count

        var bytes: [UInt8] = []
        bytes.reserveCapacity(count)
        var utf16Starts: [Int] = []
        utf16Starts.reserveCapacity(count)
        var utf16Ends: [Int] = []
        utf16Ends.reserveCapacity(count)
        var kinds: [UInt8] = []
        kinds.reserveCapacity(count)
        var mask: UInt64 = 0

        for i in 0..<count {
            let raw = utf8[i]
            let folded = lowercaseASCII(raw)
            bytes.append(folded)
            mask |= bit(for: folded)
            utf16Starts.append(i)
            utf16Ends.append(i + 1)

            let kind: UInt8
            if i == 0 {
                kind = BoundaryKind.startOfString
            } else {
                let prev = utf8[i - 1]
                let currIsSep = isASCIISeparator(raw)
                if !currIsSep && isASCIISeparator(prev) {
                    kind = BoundaryKind.afterSeparator
                } else if isASCIILower(prev) && isASCIIUpper(raw) {
                    kind = BoundaryKind.camelCase
                } else if isASCIIUpper(prev) && isASCIIUpper(raw) && i + 1 < count && isASCIILower(utf8[i + 1]) {
                    kind = BoundaryKind.camelCase
                } else {
                    kind = BoundaryKind.none
                }
            }
            kinds.append(kind)
        }

        return FoldedText(
            original: text,
            bytes: bytes,
            bitmask: mask,
            originalUTF16Indices: utf16Starts,
            originalUTF16EndIndices: utf16Ends,
            boundaryKinds: kinds
        )
    }

    private struct GraphemeInfo {
        let slice: Substring
        let utf16Start: Int
        let utf16End: Int
        let isSeparator: Bool
        let isUpper: Bool
        let isLower: Bool
    }

    private static func foldNonASCIIGrapheme(_ slice: Substring) -> String? {
        let nfd = String(slice).decomposedStringWithCanonicalMapping
        var stripped = String.UnicodeScalarView()
        for scalar in nfd.unicodeScalars {
            if scalar.properties.generalCategory == .nonspacingMark {
                continue
            }
            stripped.append(scalar)
        }
        guard !stripped.isEmpty else { return nil }
        return String(stripped).lowercased()
    }

    private static func foldUnicode(_ text: String) -> FoldedText {
        let utf8Count = text.utf8.count
        var graphemes: [GraphemeInfo] = []
        graphemes.reserveCapacity(utf8Count)

        var idx = text.startIndex
        var utf16Offset = 0
        while idx < text.endIndex {
            let next = text.index(after: idx)
            let slice = text[idx..<next]
            let utf16Len = slice.utf16.count
            let char = slice[idx]
            graphemes.append(
                GraphemeInfo(
                    slice: slice,
                    utf16Start: utf16Offset,
                    utf16End: utf16Offset + utf16Len,
                    isSeparator: isSeparatorCharacter(char),
                    isUpper: char.isUppercase,
                    isLower: char.isLowercase
                )
            )
            utf16Offset += utf16Len
            idx = next
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(utf8Count)
        var utf16Starts: [Int] = []
        utf16Starts.reserveCapacity(utf8Count)
        var utf16Ends: [Int] = []
        utf16Ends.reserveCapacity(utf8Count)
        var kinds: [UInt8] = []
        kinds.reserveCapacity(utf8Count)
        var mask: UInt64 = 0

        var prevEmitted: GraphemeInfo?
        let gCount = graphemes.count
        for i in 0..<gCount {
            let g = graphemes[i]

            let kind: UInt8
            if bytes.isEmpty {
                kind = BoundaryKind.startOfString
            } else if let prev = prevEmitted {
                if !g.isSeparator && prev.isSeparator {
                    kind = BoundaryKind.afterSeparator
                } else if prev.isLower && g.isUpper {
                    kind = BoundaryKind.camelCase
                } else if prev.isUpper && g.isUpper && i + 1 < gCount && graphemes[i + 1].isLower {
                    kind = BoundaryKind.camelCase
                } else {
                    kind = BoundaryKind.none
                }
            } else {
                kind = BoundaryKind.none
            }

            // Fast path for ASCII graphemes inside a mixed Unicode string.
            if isPureASCII(g.slice) {
                var isFirst = true
                for raw in g.slice.utf8 {
                    let folded = lowercaseASCII(raw)
                    bytes.append(folded)
                    mask |= bit(for: folded)
                    utf16Starts.append(g.utf16Start)
                    utf16Ends.append(g.utf16End)
                    kinds.append(isFirst ? kind : BoundaryKind.none)
                    isFirst = false
                }
                prevEmitted = g
                continue
            }

            guard let folded = foldNonASCIIGrapheme(g.slice), !folded.isEmpty else {
                continue
            }

            var isFirst = true
            for foldedByte in folded.utf8 {
                bytes.append(foldedByte)
                mask |= bit(for: foldedByte)
                utf16Starts.append(g.utf16Start)
                utf16Ends.append(g.utf16End)
                kinds.append(isFirst ? kind : BoundaryKind.none)
                isFirst = false
            }
            prevEmitted = g
        }

        return FoldedText(
            original: text,
            bytes: bytes,
            bitmask: mask,
            originalUTF16Indices: utf16Starts,
            originalUTF16EndIndices: utf16Ends,
            boundaryKinds: kinds
        )
    }

    private static func isSeparatorCharacter(_ char: Character) -> Bool {
        switch char {
        case " ", "-", "_", "/", ".":
            return true
        default:
            return false
        }
    }
}
