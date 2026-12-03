import XCTest
@testable import VoiceInkLib

/// Opt-in end-to-end check of file-language detection against a real recording, using the
/// production path: AudioConverter (convert + chunk) → bundled whisper-server over HTTP →
/// FileTranscriptionManager.detectFileLanguage. Skipped unless VOICEINK_E2E_LANG_FILE is set.
///
///   VOICEINK_E2E_LANG_FILE="/path/recording.m4a" VOICEINK_E2E_LANG_EXPECT=ru \
///     swift test --filter FileLanguageE2ETests
///
/// Needs the app NOT running (uses whisper port 8178) and a valid ~/.config/voiceink/config.json.
final class FileLanguageE2ETests: XCTestCase {

    func testDetectsLanguageOfRealRecording() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["VOICEINK_E2E_LANG_FILE"], !path.isEmpty else {
            throw XCTSkip("set VOICEINK_E2E_LANG_FILE to run")
        }
        let expected = env["VOICEINK_E2E_LANG_EXPECT"] ?? "ru"

        let transcriber = Transcriber(config: Config.load())
        try transcriber.startServer()
        defer { transcriber.stopServer() }

        let converter = AudioConverter()
        let wav = try await converter.convert(fileURL: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(at: wav) }
        let chunks = try converter.splitIntoChunks(wavURL: wav)
        defer { for c in chunks where c.url != wav { try? FileManager.default.removeItem(at: c.url) } }
        XCTAssertGreaterThan(chunks.count, 1)

        let language = await FileTranscriptionManager.detectFileLanguage(chunks: chunks, transcriber: transcriber)
        XCTAssertEqual(language, expected)

        // A wrong lock must not override confident speech: re-check a real speech chunk
        // against the opposite language, as runASR does on a script mismatch.
        let wrongLock = expected == "en" ? "ru" : "en"
        let probe = try await transcriber.detectLanguage(audioURL: chunks[1].url, timeout: 120)
        XCTAssertEqual(probe.language, expected)
        XCTAssertFalse(Transcriber.shouldForceExpectedLanguage(chunkDetection: probe, expected: wrongLock))
    }
}
