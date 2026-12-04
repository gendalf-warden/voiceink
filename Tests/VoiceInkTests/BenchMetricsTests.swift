import XCTest
@testable import VoiceInkLib

/// Scoring functions of the model bench (Tests/VoiceInkTests/ModelBench). Pure, always run.
final class BenchMetricsTests: XCTestCase {
    typealias M = BenchMetrics

    // MARK: Tokenization

    func testNormalizationIgnoresCaseYoAccentsAndPunctuation() {
        XCTAssertEqual(M.words("Ещё раз, ПРИВЕТ!"), ["еще", "раз", "привет"])
        XCTAssertEqual(M.words("приве\u{301}т"), ["привет"])
        XCTAssertEqual(M.words("кто-то сказал: «да»"), ["кто", "то", "сказал", "да"])
    }

    func testTokenizeAttachesTrailingPunctuation() {
        let t = M.tokenize("Да, конечно. А ты?")
        XCTAssertEqual(t, [
            .init(word: "да", punct: .comma),
            .init(word: "конечно", punct: .stop),
            .init(word: "а", punct: .none),
            .init(word: "ты", punct: .stop),
        ])
    }

    func testStandalonePunctuationAttachesToPreviousWord() {
        XCTAssertEqual(M.tokenize("ну ... ладно")[0], .init(word: "ну", punct: .stop))
        XCTAssertEqual(M.tokenize("— привет")[0], .init(word: "привет", punct: .none))
    }

    func testMarkupIsStripped() {
        let draft = "# reference — max_seconds: 900\n[00:00] Привет.\n[1:02:03] Пока."
        XCTAssertEqual(M.words(draft), ["привет", "пока"])
    }

    // MARK: Word errors

    func testIdenticalTextsHaveNoErrors() throws {
        let c = try XCTUnwrap(M.errors(reference: "один два три", hypothesis: "Один, два — три!"))
        XCTAssertEqual(c.errors, 0)
        XCTAssertEqual(c.wordErrorRate, 0)
        XCTAssertEqual(c.referenceWords, 3)
    }

    func testCountsSubstitutionDeletionInsertion() throws {
        // ref: a b c d   hyp: a x c d e   → sub(b→x), ins(e)
        let c1 = try XCTUnwrap(M.errors(reference: ["a", "b", "c", "d"], hypothesis: ["a", "x", "c", "d", "e"]))
        XCTAssertEqual([c1.substitutions, c1.deletions, c1.insertions], [1, 0, 1])
        XCTAssertEqual(c1.wordErrorRate, 0.5, accuracy: 1e-9)
        // ref: a b c   hyp: a c → del(b)
        let c2 = try XCTUnwrap(M.errors(reference: ["a", "b", "c"], hypothesis: ["a", "c"]))
        XCTAssertEqual([c2.substitutions, c2.deletions, c2.insertions], [0, 1, 0])
    }

    func testEmptySides() throws {
        let allDeleted = try XCTUnwrap(M.errors(reference: ["a", "b"], hypothesis: []))
        XCTAssertEqual(allDeleted.deletions, 2)
        XCTAssertEqual(allDeleted.wordErrorRate, 1)
        let allInserted = try XCTUnwrap(M.errors(reference: [], hypothesis: ["a"]))
        XCTAssertEqual(allInserted.insertions, 1)
        XCTAssertEqual(allInserted.wordErrorRate, 0, "no reference words → rate defined as 0")
    }

    func testCharacterErrorRateOverAlignedWords() throws {
        // "кошка" → "кошки": 1 char of 5+3 reference chars ("кошка", "дом")
        let c = try XCTUnwrap(M.errors(reference: "кошка дом", hypothesis: "кошки дом"))
        XCTAssertEqual(c.characterErrors, 1)
        XCTAssertEqual(c.referenceCharacters, 8)
        XCTAssertEqual(M.characterDistance("кошка", "кошки"), 1)
        XCTAssertEqual(M.characterDistance("", "abc"), 3)
    }

    func testAlignmentRefusesHugeInputs() {
        let big = Array(repeating: "w", count: 20_000)
        XCTAssertNil(M.align(big, big))
    }

    // MARK: Punctuation

    func testPerfectPunctuation() throws {
        let s = try XCTUnwrap(M.punctuation(reference: "Да, конечно. Пока.", hypothesis: "да, конечно. пока."))
        XCTAssertEqual(s.overall.f1, 1, accuracy: 1e-9)
        XCTAssertEqual(s.comma.truePositives, 1)
        XCTAssertEqual(s.stop.truePositives, 2)
    }

    func testMissingAndWrongMarks() throws {
        // ref: "да, конечно. пока."  hyp: "да конечно, пока."
        // да: ref comma, hyp none → comma FN
        // конечно: ref stop, hyp comma → stop FN + comma FP
        // пока: stop TP
        let s = try XCTUnwrap(M.punctuation(reference: "да, конечно. пока.", hypothesis: "да конечно, пока."))
        XCTAssertEqual(s.comma, .init(truePositives: 0, falsePositives: 1, falseNegatives: 1))
        XCTAssertEqual(s.stop, .init(truePositives: 1, falsePositives: 0, falseNegatives: 1))
        XCTAssertEqual(s.overall.precision, 0.5, accuracy: 1e-9)
        XCTAssertEqual(s.overall.recall, 1.0 / 3.0, accuracy: 1e-9)
    }

    func testPunctuationOnInsertedAndDeletedWords() throws {
        // hyp drops "конечно." (stop FN) and adds "ну," (comma FP)
        let s = try XCTUnwrap(M.punctuation(reference: "да конечно. пока", hypothesis: "ну, да пока"))
        XCTAssertEqual(s.stop.falseNegatives, 1)
        XCTAssertEqual(s.comma.falsePositives, 1)
    }

    // MARK: LLM changes

    func testPunctuationOnlyEditIsNotAChange() {
        let r = M.changes(input: "привет как дела", output: "Привет! Как дела?")
        XCTAssertEqual(r.counts.errors, 0)
        XCTAssertTrue(r.examples.isEmpty)
    }

    func testRewordingIsCountedWithExamples() {
        let r = M.changes(input: "ну он как бы сказал что придет", output: "Он сказал, что придёт.")
        XCTAssertEqual(r.counts.referenceWords, 7)
        XCTAssertEqual(r.counts.deletions, 3) // ну, как, бы
        XCTAssertEqual(r.examples, ["ну → ∅", "как бы → ∅"])
    }

    // MARK: Stats / paths

    func testLatencyPercentiles() {
        let s = M.latency([1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
        XCTAssertEqual(s.count, 10)
        XCTAssertEqual(s.mean, 5.5, accuracy: 1e-9)
        XCTAssertEqual(s.p50, 5)
        XCTAssertEqual(s.p95, 10)
        XCTAssertEqual(M.latency([]).count, 0)
    }

    func testCoreMLEncoderPathFollowsWhisperRule() {
        XCTAssertEqual(M.coreMLEncoderPath(forModel: "/m/ggml-large-v3-turbo-q5_0.bin"),
                       "/m/ggml-large-v3-turbo-encoder.mlmodelc")
        XCTAssertEqual(M.coreMLEncoderPath(forModel: "/m/ggml-large-v3.bin"),
                       "/m/ggml-large-v3-encoder.mlmodelc")
    }
}
