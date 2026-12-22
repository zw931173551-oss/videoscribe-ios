import Foundation

struct BrandLexicon: Sendable {
    struct Entry: Decodable, Identifiable, Sendable {
        let name: String
        let aliases: [String]
        let suggest: Bool
        let brand: String?
        var id: String { name }
    }

    struct Match: Identifiable, Sendable {
        let offset: Int
        let original: String
        let entry: Entry
        let exactTones: Bool
        var id: String { "\(offset)-\(entry.id)" }

        func applying(to text: String) -> String? {
            guard let start = text.index(text.startIndex, offsetBy: offset, limitedBy: text.endIndex),
                  let end = text.index(start, offsetBy: original.count, limitedBy: text.endIndex),
                  text[start..<end] == original else { return nil }
            return text.replacingCharacters(in: start..<end, with: entry.name)
        }
    }

    static let bundled: BrandLexicon = {
        guard let url = Bundle.main.url(forResource: "brands", withExtension: "json", subdirectory: "BrandData"),
              let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            return BrandLexicon(entries: [])
        }
        let readings = Bundle.main.url(forResource: "readings", withExtension: "json", subdirectory: "BrandData")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String: [String]].self, from: $0) }
        return BrandLexicon(entries: entries, polyphonic: readings ?? [:])
    }()

    private struct SearchableEntry: Sendable {
        let entry: Entry
        let keys: [String]
    }

    private struct IndexedEntry: Sendable {
        let entry: Entry
        let canonicalID: String
        let units: [String]
        let tonedReadings: Set<String>
    }

    private static let digitReadings: [Character: [String]] = [
        "0": ["líng"],
        "1": ["yī", "yāo"],
        "2": ["èr", "liǎng"],
        "3": ["sān"],
        "4": ["sì"],
        "5": ["wǔ"],
        "6": ["liù"],
        "7": ["qī"],
        "8": ["bā"],
        "9": ["jiǔ"]
    ]

    private static let ambiguousTwoCharWords: Set<String> = [
        "未来", "即刻", "风潮", "恋家", "争先", "全家", "十足", "极客", "理想", "小名",
        "回力", "物美", "荣耀", "华为", "小米", "三星", "黄茶", "特不", "古名", "友客"
    ]

    private static let brandContextCues: [String] = [
        "店", "门店", "专卖", "旗舰", "品牌", "牌子", "买", "喝", "吃", "点单", "外卖", "打包",
        "杯", "奶茶", "咖啡", "茶饮", "茶店", "茶馆", "茶饮店", "饮品", "寿司", "烤鸭", "车", "汽车", "试驾", "换电", "手机",
        "鞋", "跑鞋", "球鞋", "充电", "会员", "优惠", "打卡", "测评", "推荐", "同款", "逛", "去"
    ]

    private static let drinkOrBrandContextCues: [String] = [
        "奶茶", "奶绿", "波霸", "茶", "咖啡", "杯", "点单", "外卖", "门店", "店铺", "品牌", "喝", "买", "打卡"
    ]

    private let entries: [SearchableEntry]
    private let index: [String: [IndexedEntry]]
    private let polyphonic: [String: [String]]

    init(entries: [Entry], polyphonic: [String: [String]] = [:]) {
        self.polyphonic = polyphonic
        self.entries = entries.map { entry in
            SearchableEntry(entry: entry, keys: ([entry.name] + entry.aliases).map(Self.searchKey))
        }

        // Deduplicate simplified/traditional variants of suggest:true entries, preferring simplified.
        var canonicalEntries: [String: Entry] = [:]
        var canonicalOrder: [String] = []
        for entry in entries where entry.suggest {
            let canonicalID = Self.canonicalName(entry.name)
            if let existing = canonicalEntries[canonicalID] {
                let existingSimplified = Self.simplified(existing.name) == existing.name
                let incomingSimplified = Self.simplified(entry.name) == entry.name
                if !existingSimplified && incomingSimplified {
                    canonicalEntries[canonicalID] = entry
                }
            } else {
                canonicalEntries[canonicalID] = entry
                canonicalOrder.append(canonicalID)
            }
        }

        var grouped: [String: [IndexedEntry]] = [:]
        for canonicalID in canonicalOrder {
            guard let entry = canonicalEntries[canonicalID] else { continue }
            let units = Self.units(of: entry.name)
            guard (2...10).contains(units.count),
                  entry.name.allSatisfy(Self.isBrandChar) else { continue }
            let expanded = Self.expandedReadings(for: units, polyphonic: polyphonic)
            let tonedSet = Set(expanded.map { $0.joined(separator: " ") })
            let indexed = IndexedEntry(entry: entry, canonicalID: canonicalID, units: units, tonedReadings: tonedSet)
            var seenToneless = Set<String>()
            for syllables in expanded {
                let tonelessKey = Self.toneless(syllables.joined(separator: " "))
                if seenToneless.insert(tonelessKey).inserted {
                    grouped[tonelessKey, default: []].append(indexed)
                }
            }
        }
        self.index = grouped
    }

    func search(_ query: String) -> [Entry] {
        let needle = Self.searchKey(String(query.prefix(64)).trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty else { return [] }
        var exact: [Entry] = []
        var partial: [Entry] = []
        for entry in entries {
            if entry.keys.contains(needle) { exact.append(entry.entry) }
            else if entry.keys.contains(where: { $0.contains(needle) }) { partial.append(entry.entry) }
        }
        return Array((exact + partial).prefix(30))
    }

    func suggestions(for text: String) -> [Match] {
        let input = Array(text)
        guard !input.isEmpty else { return [] }
        let tokens = Self.wordTokens(in: text)
        var matches: [Match] = []
        var seenMatches = Set<String>()

        for start in input.indices where Self.isBrandChar(input[start]) {
            if start > 0 && input[start].isASCII && input[start - 1].isASCII {
                if (input[start].isLetter && input[start - 1].isLetter)
                    || (input[start].isNumber && input[start - 1].isNumber) {
                    continue
                }
            }
            let run = Array(input[start...].prefix(12).prefix(while: Self.isBrandChar))
            guard run.count >= 2 else { continue }
            for length in 2...run.count {
                let endOffset = start + length
                if endOffset < input.count && input[endOffset].isASCII && run[length - 1].isASCII {
                    if (input[endOffset].isLetter && run[length - 1].isLetter)
                        || (input[endOffset].isNumber && run[length - 1].isNumber) {
                        continue
                    }
                }
                let original = String(run.prefix(length))
                let origUnits = Self.units(of: original)
                guard origUnits.count >= 2 else { continue }
                let spokenSyllables = Self.baseSyllables(for: origUnits)
                let spoken = spokenSyllables.joined(separator: " ")
                let direct = index[Self.toneless(spoken)] ?? []
                let candidates = direct.isEmpty && origUnits.count >= 4
                    ? alternatives(for: origUnits, spoken: spokenSyllables)
                    : direct
                guard candidates.count == 1, let candidate = candidates.first else { continue }
                guard original != candidate.entry.name,
                      Self.canonicalName(original) != candidate.canonicalID,
                      origUnits.count == candidate.units.count else { continue }

                var nonCaseDiffs = 0
                var caseDiffs = 0
                for (u1, u2) in zip(origUnits, candidate.units) {
                    if u1 == u2 { continue }
                    if u1.lowercased() == u2.lowercased() { caseDiffs += 1 }
                    else { nonCaseDiffs += 1 }
                }
                guard nonCaseDiffs == 1 || (nonCaseDiffs == 0 && caseDiffs >= 1) else { continue }

                let sameTones = candidate.tonedReadings.contains(spoken)
                guard origUnits.count >= 4 || sameTones else { continue }

                let isPureHanTwoChar = origUnits.count == 2 && original.allSatisfy(Self.isHan)
                if isPureHanTwoChar {
                    guard !Self.crossesWordBoundary(start..<endOffset, tokens: tokens) else { continue }
                    let completeWord = tokens.contains { $0.range == start..<endOffset }
                    if completeWord || Self.ambiguousTwoCharWords.contains(original) {
                        guard Self.hasContext(Self.brandContextCues, in: input, around: start..<endOffset) else { continue }
                    }
                } else if original == "一点点" {
                    guard Self.hasContext(Self.drinkOrBrandContextCues, in: input, around: start..<endOffset) else { continue }
                }

                let dedupKey = "\(start)-\(candidate.entry.id)"
                if seenMatches.insert(dedupKey).inserted {
                    matches.append(Match(offset: start, original: original, entry: candidate.entry, exactTones: sameTones))
                }
            }
        }
        return Array(matches.sorted {
            if $0.exactTones != $1.exactTones { return $0.exactTones }
            if $0.original.count != $1.original.count { return $0.original.count > $1.original.count }
            return $0.offset < $1.offset
        }.prefix(6))
    }

    private func alternatives(for units: [String], spoken: [String]) -> [IndexedEntry] {
        guard spoken.count == units.count else { return [] }
        var entries: [String: IndexedEntry] = [:]
        for (position, unit) in units.enumerated() {
            for reading in polyphonic[unit] ?? [] where reading != spoken[position] {
                var variant = spoken
                variant[position] = reading
                for item in index[Self.toneless(variant.joined(separator: " "))] ?? [] {
                    entries[item.canonicalID] = item
                }
            }
        }
        return Array(entries.values)
    }

    private static func units(of text: String) -> [String] {
        var result: [String] = []
        var asciiBuffer = ""
        for ch in text {
            if ch.isASCII && ch.isLetter {
                asciiBuffer.append(ch)
            } else {
                if !asciiBuffer.isEmpty {
                    result.append(asciiBuffer)
                    asciiBuffer = ""
                }
                result.append(String(ch))
            }
        }
        if !asciiBuffer.isEmpty { result.append(asciiBuffer) }
        return result
    }

    private static func baseSyllables(for units: [String]) -> [String] {
        units.map { unit in
            if unit.count == 1, let ch = unit.first {
                if isHan(ch) { return reading(unit) }
                if let digit = digitReadings[ch]?.first { return digit }
            }
            return unit.lowercased()
        }
    }

    private static func expandedReadings(for units: [String], polyphonic: [String: [String]]) -> [[String]] {
        var variants: [[String]] = [[]]
        for unit in units {
            let options: [String]
            if unit.count == 1, let ch = unit.first {
                if isHan(ch) {
                    let base = reading(unit)
                    var list = [base]
                    for alt in polyphonic[unit] ?? [] where !list.contains(alt) {
                        list.append(alt)
                    }
                    options = list
                } else if let digits = digitReadings[ch] {
                    options = digits
                } else {
                    options = [unit.lowercased()]
                }
            } else {
                options = [unit.lowercased()]
            }

            if options.count == 1, let only = options.first {
                for idx in variants.indices { variants[idx].append(only) }
            } else {
                var next: [[String]] = []
                next.reserveCapacity(min(64, variants.count * options.count))
                for prefix in variants {
                    for opt in options {
                        next.append(prefix + [opt])
                        if next.count >= 64 { break }
                    }
                    if next.count >= 64 { break }
                }
                variants = next
            }
        }
        return variants
    }

    private struct WordToken {
        let range: Range<Int>
    }

    private static func wordTokens(in text: String) -> [WordToken] {
        let cf = text as CFString
        let utf16 = text.utf16
        let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            cf,
            CFRangeMake(0, CFStringGetLength(cf)),
            kCFStringTokenizerUnitWord,
            Locale(identifier: "zh_Hans") as CFLocale
        )
        var tokens: [WordToken] = []
        var cursorIdx = text.startIndex
        var cursorOffset = 0
        while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
            let cfRange = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard cfRange.location >= 0, cfRange.length > 0 else { continue }
            let startUTF16 = utf16.index(utf16.startIndex, offsetBy: cfRange.location, limitedBy: utf16.endIndex)
            let endUTF16 = startUTF16.flatMap { utf16.index($0, offsetBy: cfRange.length, limitedBy: utf16.endIndex) }
            guard let sIdx = startUTF16?.samePosition(in: text),
                  let eIdx = endUTF16?.samePosition(in: text) else { continue }
            let start: Int
            if sIdx >= cursorIdx {
                start = cursorOffset + text.distance(from: cursorIdx, to: sIdx)
            } else {
                start = text.distance(from: text.startIndex, to: sIdx)
            }
            let len = text.distance(from: sIdx, to: eIdx)
            let end = start + len
            cursorIdx = eIdx
            cursorOffset = end
            if end > start { tokens.append(WordToken(range: start..<end)) }
        }
        return tokens
    }

    private static func crossesWordBoundary(_ span: Range<Int>, tokens: [WordToken]) -> Bool {
        tokens.contains { token in
            (token.range.lowerBound < span.lowerBound && token.range.upperBound > span.lowerBound)
                || (token.range.lowerBound < span.upperBound && token.range.upperBound > span.upperBound)
        }
    }

    private static func hasContext(_ cues: [String], in input: [Character], around span: Range<Int>) -> Bool {
        let lower = max(0, span.lowerBound - 12)
        let upper = min(input.count, span.upperBound + 12)
        let leftWindow = String(input[lower..<span.lowerBound]).lowercased()
        let rightWindow = String(input[span.upperBound..<upper]).lowercased()
        return cues.contains { leftWindow.contains($0) || rightWindow.contains($0) }
    }

    private static func isBrandChar(_ character: Character) -> Bool {
        isHan(character) || (character.isASCII && (character.isLetter || character.isNumber))
    }

    private static func isHan(_ character: Character) -> Bool {
        guard let value = character.unicodeScalars.first?.value else { return false }
        return (0x3400...0x9FFF).contains(value)
    }

    private static func simplified(_ text: String) -> String {
        text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
    }

    private static func canonicalName(_ text: String) -> String {
        simplified(text)
            .folding(options: [.widthInsensitive, .caseInsensitive], locale: Locale(identifier: "zh-Hans"))
            .filter { !$0.isWhitespace }
    }

    private static func reading(_ text: String) -> String {
        text.applyingTransform(.mandarinToLatin, reverse: false) ?? text
    }

    private static func toneless(_ text: String) -> String {
        text.folding(options: .diacriticInsensitive, locale: Locale(identifier: "zh_Hans"))
    }

    private static func searchKey(_ text: String) -> String {
        canonicalName(text)
    }
}
