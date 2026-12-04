import XCTest
@testable import VoiceInkLib

/// Opt-in model bench: runs a real recording through the app's own speech-recognition and
/// cleanup path with the current or a candidate model, and writes a comparable report.
/// Skipped unless VOICEINK_BENCH_FILE or VOICEINK_BENCH_LLM_INPUT is set. Use
/// `scripts/model-bench.sh` rather than setting the variables by hand.
///
/// Needs the app NOT running (uses ports 8178 / 8179). Output (contains the transcript,
/// stays local): ~/Library/Application Support/VoiceInk/bench/
final class ModelBenchTests: XCTestCase {

    func testModelBench() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["VOICEINK_BENCH_FILE"] != nil || env["VOICEINK_BENCH_LLM_INPUT"] != nil else {
            throw XCTSkip("set VOICEINK_BENCH_FILE (see scripts/model-bench.sh) to run")
        }
        let settings = try BenchSettings(env: env)
        let dir = try await BenchRunner(settings: settings).run()
        let run = try BenchRun.load(runDir: dir.path)
        print("\nModel bench report: \(dir.appendingPathComponent("report.md").path)\n")
        print(BenchReport.markdown(run))

        if let asr = run.asr {
            XCTAssertGreaterThan(asr.words, 0, "speech recognition produced no text")
        }
        if let llm = run.llm {
            XCTAssertLessThan(llm.errors, max(1, llm.processed / 2), "most cleanup requests failed")
        }
    }
}
