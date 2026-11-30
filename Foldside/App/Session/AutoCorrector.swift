import UIKit

/// Autocorrect and word suggestions for tapped words on the on-screen keyboard.
///
/// It knows where each tap landed, so a correction that swaps a letter for a neighbouring key
/// ("thos" → "this") costs little, while one that needs a far-away key costs a lot. Candidates
/// come from the system dictionary's spelling guesses plus near-key substitutions; how common
/// a word is comes from the order of the dictionary's completions.
@MainActor
final class AutoCorrector {
    var centers: [Character: CGPoint] = [:]
    var keyWidth: CGFloat = 30

    private let checker = UITextChecker()
    private let language = "en_US"
    private var rankCache: [String: [String: Int]] = [:]

    struct Suggestions {
        /// The word to put in place of what was typed when a separator follows, if any.
        var correction: String?
        /// Other words for the suggestion bar (completions or alternatives).
        var others: [String]
    }

    func suggestions(for typed: String, taps: [CGPoint]) -> Suggestions {
        let word = typed.lowercased()
        guard !word.isEmpty, word.allSatisfy({ centers[$0] != nil }) else { return Suggestions(correction: nil, others: []) }
        var others = completions(word).filter { $0 != word }
        var correction: String?
        if word.count >= 2, !isWord(word) {
            let ranked = rankedCorrections(word, taps: taps)
            correction = ranked.first
            others = Array(ranked.dropFirst()) + others
        }
        var seen = Set<String>()
        others = others.filter { $0 != correction && seen.insert($0).inserted }
        return Suggestions(correction: correction.map { matchCase($0, typed) },
                           others: others.prefix(2).map { matchCase($0, typed) })
    }

    // MARK: Candidates

    private func rankedCorrections(_ word: String, taps: [CGPoint]) -> [String] {
        var candidates = Set<String>()
        let guesses = checker.guesses(forWordRange: NSRange(location: 0, length: word.utf16.count),
                                      in: word, language: language) ?? []
        for g in guesses.prefix(12) {
            let l = g.lowercased()
            if l.allSatisfy({ centers[$0] != nil }) { candidates.insert(l) }
        }
        // Near-key substitutions: one for any length, two for short words.
        let chars = Array(word)
        let near = chars.indices.map { neighbours(of: chars[$0], tap: $0 < taps.count ? taps[$0] : nil) }
        var checks = 0
        for i in chars.indices {
            for a in near[i] where a != chars[i] {
                var c = chars
                c[i] = a
                let s = String(c)
                checks += 1
                if isWord(s) { candidates.insert(s) }
            }
        }
        if chars.count <= 6 {
            outer: for i in chars.indices {
                for j in chars.indices where j > i {
                    for a in near[i] where a != chars[i] {
                        for b in near[j] where b != chars[j] {
                            var c = chars
                            c[i] = a
                            c[j] = b
                            let s = String(c)
                            checks += 1
                            if isWord(s) { candidates.insert(s) }
                            if checks > 900 { break outer }
                        }
                    }
                }
            }
        }
        let scored = candidates.map { ($0, cost($0, typed: word, taps: taps)) }
            .filter { $0.1 < 7.5 }
            .sorted { $0.1 < $1.1 }
        return scored.map(\.0)
    }

    private func neighbours(of c: Character, tap: CGPoint?) -> [Character] {
        guard let origin = tap ?? centers[c] else { return [] }
        return centers.filter { hypot($0.value.x - origin.x, $0.value.y - origin.y) < keyWidth * 1.45 }.map(\.key)
    }

    /// Lower is better: how far the taps were from the candidate's keys, plus how uncommon it is.
    private func cost(_ candidate: String, typed: String, taps: [CGPoint]) -> Double {
        let cand = Array(candidate), word = Array(typed)
        var spatial: Double
        if cand.count == word.count {
            spatial = 0
            for i in cand.indices {
                guard let center = centers[cand[i]] else { return .infinity }
                let tap = i < taps.count ? taps[i] : (centers[word[i]] ?? center)
                let d = Double(hypot(tap.x - center.x, tap.y - center.y) / keyWidth)
                spatial += min(d * d, 4)
            }
        } else {
            spatial = Double(editDistance(cand, word)) * 1.6
        }
        let rank = commonnessRank(candidate)
        return spatial + 0.45 * log2(Double(rank) + 2)
    }

    // MARK: Dictionary helpers

    private func isWord(_ w: String) -> Bool {
        checker.rangeOfMisspelledWord(in: w, range: NSRange(location: 0, length: w.utf16.count),
                                      startingAt: 0, wrap: false, language: language).location == NSNotFound
    }

    private func completions(_ prefix: String) -> [String] {
        (checker.completions(forPartialWordRange: NSRange(location: 0, length: prefix.utf16.count),
                             in: prefix, language: language) ?? [])
            .map { $0.lowercased() }
            .filter { $0.allSatisfy { centers[$0] != nil } }
    }

    /// Position of the word in the dictionary's completions for its first two letters
    /// (most likely first); unknown words rank last.
    private func commonnessRank(_ w: String) -> Int {
        let key = String(w.prefix(2))
        if rankCache[key] == nil {
            var ranks: [String: Int] = [:]
            for (i, c) in completions(key).enumerated() where ranks[c] == nil { ranks[c] = i }
            rankCache[key] = ranks
        }
        return rankCache[key]?[w] ?? 400
    }

    private func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [Int](repeating: 0, count: b.count + 1)
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }

    private func matchCase(_ w: String, _ typed: String) -> String {
        if typed.count > 1, typed == typed.uppercased() { return w.uppercased() }
        if let f = typed.first, f.isUppercase { return w.prefix(1).uppercased() + w.dropFirst() }
        return w
    }
}
