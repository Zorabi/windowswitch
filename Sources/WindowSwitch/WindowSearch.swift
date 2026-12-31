// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 dongx.
import Foundation

/// NSRanges index the original UTF-16 text, even when a Han character expands to several letters.
struct SearchMatch: Equatable {
    var rank = 0
    var title: [NSRange] = []
    var detail: [NSRange] = []
}

private struct Pinyin {
    struct Run {
        var full = ""
        var initials = ""
        var letters: [Int] = []
        var source: [NSRange] = []

        func match(_ word: String) -> (Int, NSRange)? {
            if let range = full.range(of: word) {
                let start = full.distance(from: full.startIndex, to: range.lowerBound)
                let end = full.distance(from: full.startIndex, to: range.upperBound) - 1
                return (3, NSUnionRange(source[letters[start]], source[letters[end]]))
            }
            if let range = initials.range(of: word) {
                let start = initials.distance(from: initials.startIndex, to: range.lowerBound)
                let end = initials.distance(from: initials.startIndex, to: range.upperBound) - 1
                return (4, NSUnionRange(source[start], source[end]))
            }
            return nil
        }
    }

    private static let chinese = try! NSRegularExpression(pattern: #"\p{Han}+"#)
    private var runs: [Run] = []

    init(_ text: String) {
        let string = text as NSString
        for match in Self.chinese.matches(in: text, range: NSRange(location: 0, length: string.length)) {
            let original = string.substring(with: match.range)
            guard let latin = original.applyingTransform(.mandarinToLatin, reverse: false) else { continue }
            let syllables = latin.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                .split(whereSeparator: \.isWhitespace)
            guard syllables.count == original.count else { continue }
            var run = Run()
            var offset = match.range.location
            for (character, syllable) in zip(original, syllables) {
                let length = character.utf16.count
                run.full += syllable
                run.initials.append(syllable.first!)
                run.letters += repeatElement(run.source.count, count: syllable.count)
                run.source.append(NSRange(location: offset, length: length))
                offset += length
            }
            runs.append(run)
        }
    }

    func match(_ word: String) -> (Int, NSRange)? {
        runs.compactMap { $0.match(word) }.min { $0.0 < $1.0 }
    }
}

/// Only strings in the current catalog are retained. No search data goes to defaults or diagnostics.
struct WindowSearch {
    private var phonetics = [String: Pinyin]()

    mutating func prepare(_ texts: Set<String>) {
        phonetics = phonetics.filter { texts.contains($0.key) }
        for text in texts where phonetics[text] == nil { phonetics[text] = Pinyin(text) }
    }

    struct Query {
        let words: [String]
        let phrase: String?
        init(_ text: String) {
            words = text.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
            phrase = words.count > 1 ? words.joined(separator: " ") : nil
        }
    }

    func match(_ query: Query, title: String, detail: String) -> SearchMatch? {
        var result = SearchMatch()
        for word in query.words {
            let a = direct(word, in: title)
            let b = direct(word, in: detail)
            if let rank = [a?.0, b?.0].compactMap({ $0 }).min() {
                result.rank += rank
                if let a { result.title.append(a.1) }
                if let b { result.detail.append(b.1) }
                continue
            }
            guard word.utf8.allSatisfy({ (97...122).contains($0) }) else { return nil }
            let titleHit = phonetics[title]?.match(word)
            let detailHit = phonetics[detail]?.match(word)
            guard let rank = [titleHit?.0, detailHit?.0].compactMap({ $0 }).min() else { return nil }
            result.rank += rank
            if let titleHit { result.title.append(titleHit.1) }
            if let detailHit { result.detail.append(detailHit.1) }
        }
        if let phrase = query.phrase, direct(phrase, in: title)?.0 == 0 || direct(phrase, in: detail)?.0 == 0 {
            result.rank = 0
        }
        return result
    }

    private func direct(_ word: String, in text: String) -> (Int, NSRange)? {
        guard let range = text.localizedStandardRange(of: word) else { return nil }
        let rank = range.lowerBound == text.startIndex ? (range.upperBound == text.endIndex ? 0 : 1) : 2
        return (rank, NSRange(range, in: text))
    }
}
