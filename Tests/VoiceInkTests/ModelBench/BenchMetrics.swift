import Foundation
@testable import VoiceInkLib

/// Pure scoring functions for the model bench (see ModelBenchTests.swift). No I/O.
///
/// Texts are compared as normalized word sequences: lowercased, `ё`→`е`, combining
/// accents stripped, split on anything that is not a letter or digit. Punctuation and
/// case therefore never count as word errors — they are scored separately.
enum BenchMetrics {

    // MARK: - Tokens

    /// Punctuation class attached to the end of a word. `stop` = . ! ? …
    enum Punct: String, Codable, Equatable {
        case none, comma, stop
    }

    struct Token: Equatable {
        let word: String
        let punct: Punct
    }

    /// Remove `[mm:ss]` / `[h:mm:ss]` chunk markers and `#` comment lines (reference
    /// files and drafts carry both).
    static func stripMarkup(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
        let joined = lines.joined(separator: "\n")
        return joined.replacingOccurrences(
            of: "\\[\\d{1,2}(:\\d{2}){1,2}\\]", with: " ", options: .regularExpression)
    }

    static func normalizeWord(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "ё", with: "е")
            .stripCombiningAccents()
    }

    private static func punctClass(_ trailing: String) -> Punct {
        if trailing.contains(where: { ".!?…".contains($0) }) { return .stop }
        if trailing.contains(",") { return .comma }
        return .none
    }

    private static func stronger(_ a: Punct, _ b: Punct) -> Punct {
        if a == .stop || b == .stop { return .stop }
        if a == .comma || b == .comma { return .comma }
        return .none
    }

    /// Words with the punctuation that follows them. A hyphenated / apostrophized token
    /// ("кто-то", "don't") becomes several words; its trailing punctuation goes to the
    /// last one. A standalone punctuation token ("—", "...") attaches to the previous word.
    static func tokenize(_ text: String) -> [Token] {
        var out: [Token] = []
        for raw in stripMarkup(text).split(whereSeparator: { $0.isWhitespace }) {
            var parts: [String] = []
            var current = ""
            var trailing = ""
            for ch in raw {
                if ch.isLetter || ch.isNumber {
                    current.append(ch)
                    trailing = ""
                } else {
                    if !current.isEmpty { parts.append(current); current = "" }
                    trailing.append(ch)
                }
            }
            if !current.isEmpty { parts.append(current) }
            let punct = punctClass(trailing)
            if parts.isEmpty {
                if punct != .none, let last = out.popLast() {
                    out.append(Token(word: last.word, punct: stronger(last.punct, punct)))
                }
                continue
            }
            for (i, part) in parts.enumerated() {
                out.append(Token(word: normalizeWord(part), punct: i == parts.count - 1 ? punct : .none))
            }
        }
        return out
    }

    static func words(_ text: String) -> [String] { tokenize(text).map(\.word) }

    // MARK: - Alignment

    enum AlignOp: Equatable {
        case match(Int, Int)   // ref index, hyp index
        case sub(Int, Int)
        case del(Int)          // ref word missing from hyp
        case ins(Int)          // hyp word not in ref
    }

    /// Above this many DP cells alignment is skipped (≈ 15k × 15k words; ~225 MB backtrace).
    static let maxAlignmentCells = 225_000_000

    /// Minimum-edit (Levenshtein) word alignment. Returns nil if the inputs are too long.
    static func align(_ ref: [String], _ hyp: [String]) -> [AlignOp]? {
        let n = ref.count, m = hyp.count
        if (n + 1) * (m + 1) > maxAlignmentCells { return nil }
        // Backtrace codes: 0 diag-match, 1 diag-sub, 2 up (del), 3 left (ins)
        var trace = [UInt8](repeating: 0, count: (n + 1) * (m + 1))
        var prev = [Int](0...m)
        var cur = [Int](repeating: 0, count: m + 1)
        for j in 0...m { trace[j] = 3 }
        trace.withUnsafeMutableBufferPointer { tr in
            for i in stride(from: 1, through: n, by: 1) {
                cur[0] = i
                tr[i * (m + 1)] = 2
                let r = ref[i - 1]
                if m > 0 {
                    for j in 1...m {
                        let same = r == hyp[j - 1]
                        let diag = prev[j - 1] + (same ? 0 : 1)
                        let up = prev[j] + 1
                        let left = cur[j - 1] + 1
                        var best = diag, code: UInt8 = same ? 0 : 1
                        if up < best { best = up; code = 2 }
                        if left < best { best = left; code = 3 }
                        cur[j] = best
                        tr[i * (m + 1) + j] = code
                    }
                }
                swap(&prev, &cur)
            }
        }
        var ops: [AlignOp] = []
        ops.reserveCapacity(max(n, m))
        var i = n, j = m
        while i > 0 || j > 0 {
            if i == 0 { j -= 1; ops.append(.ins(j)); continue }
            if j == 0 { i -= 1; ops.append(.del(i)); continue }
            switch trace[i * (m + 1) + j] {
            case 0: i -= 1; j -= 1; ops.append(.match(i, j))
            case 1: i -= 1; j -= 1; ops.append(.sub(i, j))
            case 2: i -= 1; ops.append(.del(i))
            default: j -= 1; ops.append(.ins(j))
            }
        }
        return ops.reversed()
    }

    // MARK: - Word / character errors

    struct ErrorCounts: Codable, Equatable {
        var substitutions = 0
        var deletions = 0
        var insertions = 0
        var referenceWords = 0
        /// Character edits over aligned words (see `errors(reference:hypothesis:)`).
        var characterErrors = 0
        var referenceCharacters = 0

        var errors: Int { substitutions + deletions + insertions }
        var wordErrorRate: Double { referenceWords == 0 ? 0 : Double(errors) / Double(referenceWords) }
        var characterErrorRate: Double {
            referenceCharacters == 0 ? 0 : Double(characterErrors) / Double(referenceCharacters)
        }
    }

    static func characterDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = [Int](0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1), prev[j] + 1, cur[j - 1] + 1)
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    /// Word error counts of `hyp` against `ref`. The character error rate is computed over
    /// the word alignment (substituted pairs by character distance, inserted/deleted words
    /// by length), which keeps it linear-memory on hour-long texts; spaces are not counted.
    static func errors(reference ref: [String], hypothesis hyp: [String]) -> ErrorCounts? {
        guard let ops = align(ref, hyp) else { return nil }
        return counts(ops, ref, hyp)
    }

    private static func counts(_ ops: [AlignOp], _ ref: [String], _ hyp: [String]) -> ErrorCounts {
        var c = ErrorCounts()
        c.referenceWords = ref.count
        c.referenceCharacters = ref.reduce(0) { $0 + $1.count }
        for op in ops {
            switch op {
            case .match: break
            case .sub(let i, let j):
                c.substitutions += 1
                c.characterErrors += characterDistance(ref[i], hyp[j])
            case .del(let i):
                c.deletions += 1
                c.characterErrors += ref[i].count
            case .ins(let j):
                c.insertions += 1
                c.characterErrors += hyp[j].count
            }
        }
        return c
    }

    static func errors(reference: String, hypothesis: String) -> ErrorCounts? {
        errors(reference: words(reference), hypothesis: words(hypothesis))
    }

    // MARK: - Punctuation

    struct ClassScore: Codable, Equatable {
        var truePositives = 0
        var falsePositives = 0
        var falseNegatives = 0
        var precision: Double { ratio(truePositives, truePositives + falsePositives) }
        var recall: Double { ratio(truePositives, truePositives + falseNegatives) }
        var f1: Double {
            let p = precision, r = recall
            return p + r == 0 ? 0 : 2 * p * r / (p + r)
        }
        private func ratio(_ a: Int, _ b: Int) -> Double { b == 0 ? 0 : Double(a) / Double(b) }
    }

    struct PunctuationScore: Codable, Equatable {
        var comma = ClassScore()
        var stop = ClassScore()
        var overall: ClassScore {
            ClassScore(truePositives: comma.truePositives + stop.truePositives,
                       falsePositives: comma.falsePositives + stop.falsePositives,
                       falseNegatives: comma.falseNegatives + stop.falseNegatives)
        }
    }

    /// Punctuation of `hypothesis` scored against `reference` on the word alignment: for
    /// each aligned word pair the mark after the word must match (comma vs sentence stop).
    /// Marks on inserted words are false positives, marks on deleted words false negatives.
    static func punctuation(reference: String, hypothesis: String) -> PunctuationScore? {
        let ref = tokenize(reference), hyp = tokenize(hypothesis)
        guard let ops = align(ref.map(\.word), hyp.map(\.word)) else { return nil }
        var score = PunctuationScore()
        func add(_ p: Punct, _ update: (inout ClassScore) -> Void) {
            switch p {
            case .comma: update(&score.comma)
            case .stop: update(&score.stop)
            case .none: break
            }
        }
        for op in ops {
            switch op {
            case .match(let i, let j), .sub(let i, let j):
                let r = ref[i].punct, h = hyp[j].punct
                if r == h {
                    add(r) { $0.truePositives += 1 }
                } else {
                    add(h) { $0.falsePositives += 1 }
                    add(r) { $0.falseNegatives += 1 }
                }
            case .del(let i):
                add(ref[i].punct) { $0.falseNegatives += 1 }
            case .ins(let j):
                add(hyp[j].punct) { $0.falsePositives += 1 }
            }
        }
        return score
    }

    // MARK: - LLM fidelity

    /// Word edits the post-processing model made to its input (punctuation and case
    /// excluded), plus up to `maxExamples` human-readable edit spans like
    /// "как бы → ∅" or "сказал → говорил".
    static func changes(input: String, output: String, maxExamples: Int = 5) -> (counts: ErrorCounts, examples: [String]) {
        let a = words(input), b = words(output)
        guard let ops = align(a, b) else {
            return (ErrorCounts(referenceWords: a.count), ["(too long to align)"])
        }
        let c = counts(ops, a, b)
        var examples: [String] = []
        var from: [String] = [], to: [String] = []
        func flush() {
            if !from.isEmpty || !to.isEmpty, examples.count < maxExamples {
                let l = from.isEmpty ? "∅" : from.joined(separator: " ")
                let r = to.isEmpty ? "∅" : to.joined(separator: " ")
                examples.append("\(l) → \(r)")
            }
            from = []; to = []
        }
        for op in ops {
            switch op {
            case .match: flush()
            case .sub(let i, let j): from.append(a[i]); to.append(b[j])
            case .del(let i): from.append(a[i])
            case .ins(let j): to.append(b[j])
            }
        }
        flush()
        return (c, examples)
    }

    // MARK: - Stats

    struct LatencyStats: Codable, Equatable {
        var count = 0
        var mean = 0.0
        var p50 = 0.0
        var p95 = 0.0
        var max = 0.0
    }

    static func latency(_ xs: [Double]) -> LatencyStats {
        guard !xs.isEmpty else { return LatencyStats() }
        let s = xs.sorted()
        func pct(_ p: Double) -> Double {
            let rank = Int((p * Double(s.count)).rounded(.up)) - 1
            return s[Swift.max(0, Swift.min(s.count - 1, rank))]
        }
        return LatencyStats(count: s.count, mean: s.reduce(0, +) / Double(s.count),
                            p50: pct(0.5), p95: pct(0.95), max: s.last!)
    }

    /// whisper.cpp's rule for the CoreML encoder next to a model: drop the extension and a
    /// trailing quantization suffix like "-q5_0", then append "-encoder.mlmodelc".
    static func coreMLEncoderPath(forModel path: String) -> String {
        var base = (path as NSString).deletingPathExtension
        if let dash = base.lastIndex(of: "-") {
            let suffix = Array(base[dash...])
            if suffix.count == 5, suffix[1] == "q", suffix[3] == "_" {
                base = String(base[..<dash])
            }
        }
        return base + "-encoder.mlmodelc"
    }
}
