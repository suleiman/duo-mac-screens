import UIKit

/// Turns a finger's path across the on-screen letter keys into likely words.
///
/// Candidates come from the system English dictionary (UITextChecker completions, which are
/// returned most likely first). A word qualifies when it starts on the key where the swipe
/// began, ends near where it lifted, and its letters appear in order along the path. The
/// survivors are ranked by how closely the path matches the shape of the word on the keyboard,
/// with a nudge toward more common words.
@MainActor
final class SwipeDecoder {
    /// Centers of the letter keys, in the keyboard view's coordinates.
    var centers: [Character: CGPoint] = [:]
    var keyWidth: CGFloat = 30

    private let checker = UITextChecker()
    private let language = "en_US"
    private static let samples = 40

    func decode(_ path: [CGPoint], limit: Int = 4) -> [String] {
        guard path.count >= 3, !centers.isEmpty else { return [] }
        let seq = letters(along: path)
        guard seq.count >= 2, let first = seq.first, let end = path.last else { return [] }
        let lastCandidates = Set(centers.filter { distance($0.value, end) < keyWidth * 1.25 }.map(\.key))

        // Prefixes to ask the dictionary about: the first letter, plus one or two letters the
        // path passed early on.
        var prefixes: [String] = []
        let head = Array(seq.prefix(9))
        for i in 1..<head.count { prefixes.append(String([first, head[i]])) }
        for i in 1..<head.count {
            for j in (i + 1)..<max(i + 1, head.count) where j < head.count {
                prefixes.append(String([first, head[i], head[j]]))
            }
        }
        prefixes.append(String(first))

        var rank: [String: Int] = [:]
        var seen = Set<String>()
        for prefix in prefixes where seen.insert(prefix).inserted {
            if prefix.count >= 2, isWord(prefix) { rank[prefix] = min(rank[prefix] ?? .max, 2) }
            let list = checker.completions(forPartialWordRange: NSRange(location: 0, length: prefix.utf16.count),
                                           in: prefix, language: language) ?? []
            for (i, w) in list.enumerated() {
                let word = w.lowercased()
                if rank[word].map({ i < $0 }) ?? true { rank[word] = i }
            }
        }

        var scored: [(String, Double)] = []
        for (word, r) in rank {
            let chars = Array(word)
            guard chars.count >= 2, chars.allSatisfy({ centers[$0] != nil }),
                  chars.first == first, let last = chars.last, lastCandidates.contains(last),
                  isSubsequence(chars, of: seq) else { continue }
            let shape = shapeDistance(word: chars, path: path) / keyWidth
            let commonness = 0.12 * log2(Double(r) + 2)
            let lengthMismatch = abs(Double(chars.count) - Double(seq.count) * 0.55) * 0.015
            scored.append((word, shape + commonness + lengthMismatch))
        }
        return scored.sorted { $0.1 < $1.1 }.prefix(limit).map(\.0)
    }

    // MARK: Path → letters

    private func nearestLetter(_ p: CGPoint) -> Character? {
        var best: (Character, CGFloat)?
        for (c, center) in centers {
            let d = distance(p, center)
            if d < (best?.1 ?? .infinity) { best = (c, d) }
        }
        guard let b = best, b.1 < keyWidth * 0.9 else { return nil }
        return b.0
    }

    private func letters(along path: [CGPoint]) -> [Character] {
        var out: [Character] = []
        for p in path {
            guard let c = nearestLetter(p) else { continue }
            if out.last != c { out.append(c) }
        }
        return out
    }

    /// Letters of the word appear in order along the path; a doubled letter ("ll") can use the
    /// same pass over its key.
    private func isSubsequence(_ word: [Character], of seq: [Character]) -> Bool {
        var j = 0
        var previous: Character?
        for c in word {
            if c == previous { continue }
            while j < seq.count && seq[j] != c { j += 1 }
            if j == seq.count { return false }
            j += 1
            previous = c
        }
        return true
    }

    private func isWord(_ w: String) -> Bool {
        checker.rangeOfMisspelledWord(in: w, range: NSRange(location: 0, length: w.utf16.count),
                                      startingAt: 0, wrap: false, language: language).location == NSNotFound
    }

    // MARK: Shape matching

    private func shapeDistance(word: [Character], path: [CGPoint]) -> Double {
        var ideal: [CGPoint] = []
        for c in word {
            guard let p = centers[c] else { continue }
            if ideal.last != p { ideal.append(p) }
        }
        if ideal.count == 1 { ideal.append(ideal[0]) }
        let a = resample(path, Self.samples)
        let b = resample(ideal, Self.samples)
        var total: CGFloat = 0
        for i in 0..<Self.samples { total += distance(a[i], b[i]) }
        return Double(total / CGFloat(Self.samples))
    }

    private func resample(_ points: [CGPoint], _ n: Int) -> [CGPoint] {
        guard points.count > 1 else { return Array(repeating: points.first ?? .zero, count: n) }
        var lengths: [CGFloat] = [0]
        for i in 1..<points.count { lengths.append(lengths[i - 1] + distance(points[i - 1], points[i])) }
        let total = lengths.last ?? 0
        guard total > 0 else { return Array(repeating: points[0], count: n) }
        var out: [CGPoint] = []
        var seg = 1
        for k in 0..<n {
            let target = total * CGFloat(k) / CGFloat(n - 1)
            while seg < points.count - 1 && lengths[seg] < target { seg += 1 }
            let l0 = lengths[seg - 1], l1 = lengths[seg]
            let t = l1 > l0 ? (target - l0) / (l1 - l0) : 0
            let p0 = points[seg - 1], p1 = points[seg]
            out.append(CGPoint(x: p0.x + (p1.x - p0.x) * t, y: p0.y + (p1.y - p0.y) * t))
        }
        return out
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
}
