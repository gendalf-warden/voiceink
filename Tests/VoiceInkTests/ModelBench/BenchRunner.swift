import Foundation
@testable import VoiceInkLib

// MARK: - Settings

/// Bench settings, read from environment variables (see scripts/model-bench.sh).
struct BenchSettings {
    var audioFile: String?
    var maxSeconds: Double?
    var runASR = true
    var runLLM = true
    var whisperModel: String?
    var whisperServer: String?
    var llmModel: String?
    var llamaServer: String?
    var llmInputRun: String?
    var mode: PostProcessingMode = .smart
    var translateTarget: String?
    var referenceFile: String?
    var baselineRun: String?
    var root: URL
    var label: String?

    static let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/VoiceInk/bench")

    init(env: [String: String]) throws {
        func value(_ key: String) -> String? {
            guard let v = env[key]?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
            return v
        }
        audioFile = value("VOICEINK_BENCH_FILE")
        if let s = value("VOICEINK_BENCH_MAX_SECONDS") {
            guard let d = Double(s), d > 0 else { throw BenchError.config("VOICEINK_BENCH_MAX_SECONDS must be a positive number") }
            maxSeconds = d
        }
        if let stages = value("VOICEINK_BENCH_STAGES") {
            let set = Set(stages.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            runASR = set.contains("asr")
            runLLM = set.contains("llm")
            guard runASR || runLLM else { throw BenchError.config("VOICEINK_BENCH_STAGES must contain asr and/or llm") }
        }
        whisperModel = value("VOICEINK_BENCH_WHISPER_MODEL")
        whisperServer = value("VOICEINK_BENCH_WHISPER_SERVER")
        llmModel = value("VOICEINK_BENCH_LLM_MODEL")
        llamaServer = value("VOICEINK_BENCH_LLAMA_SERVER")
        llmInputRun = value("VOICEINK_BENCH_LLM_INPUT")
        if let m = value("VOICEINK_BENCH_LLM_MODE") {
            guard let mode = PostProcessingMode(rawValue: m), mode != .off else {
                throw BenchError.config("VOICEINK_BENCH_LLM_MODE must be 'punctuation' or 'translate'")
            }
            self.mode = mode
        }
        translateTarget = value("VOICEINK_BENCH_TRANSLATE_TARGET")
        referenceFile = value("VOICEINK_BENCH_REFERENCE")
        baselineRun = value("VOICEINK_BENCH_BASELINE")
        root = value("VOICEINK_BENCH_OUT").map { URL(fileURLWithPath: $0) } ?? Self.defaultRoot
        label = value("VOICEINK_BENCH_LABEL")

        if runASR && audioFile == nil { throw BenchError.config("speech-recognition stage needs VOICEINK_BENCH_FILE") }
        if runLLM && !runASR && llmInputRun == nil {
            throw BenchError.config("cleanup-only run needs VOICEINK_BENCH_LLM_INPUT (a previous run folder)")
        }
    }
}

enum BenchError: Error, CustomStringConvertible {
    case config(String)
    case environment(String)
    var description: String {
        switch self {
        case .config(let s): return "Bench configuration: \(s)"
        case .environment(let s): return "Bench environment: \(s)"
        }
    }
}

// MARK: - Results (run.json)

struct BenchRun: Codable {
    var schema = 1
    var label: String
    var startedAt: Date
    var machine: Machine
    var audio: AudioInfo
    var asr: ASRResult?
    var llm: LLMResult?

    struct Machine: Codable {
        var chip: String
        var ramGB: Int
        var macOS: String
    }

    struct AudioInfo: Codable {
        var fileName: String
        var filePath: String
        var maxSeconds: Double?
        var coveredSeconds: Double
        var chunkCount: Int
    }

    struct Quality: Codable {
        var referenceFile: String
        var words: BenchMetrics.ErrorCounts
        var punctuation: BenchMetrics.PunctuationScore
    }

    struct Probe: Codable {
        var chunk: Int
        var language: String
        var probability: Double
        var hasText: Bool
        var confident: Bool
    }

    struct ASRChunk: Codable {
        var index: Int
        var start: Double
        var end: Double
        var peak: Double
        var latency: Double
        var text: String
        /// ok | kept-other-language | forced-expected | dropped | failed
        var action: String
        var error: String?
    }

    struct ASRResult: Codable {
        var serverPath: String
        var modelPath: String
        var modelSizeMB: Double
        var coreMLEncoder: String
        var coreMLEncoderFound: Bool
        var loadSeconds: Double
        var wallSeconds: Double
        var realtimeFactor: Double
        var latency: BenchMetrics.LatencyStats
        var peakServerRSSMB: Double
        var probes: [Probe]
        var lockedLanguage: String?
        var productionLockedLanguage: String?
        var chunks: [ASRChunk]
        var emptyChunks: Int
        var silentChunks: Int
        var silentChunksWithText: Int
        var failedChunks: Int
        var keptOtherLanguage: Int
        var forcedExpected: Int
        var droppedMismatch: Int
        var words: Int
        var vsReference: Quality?
        var baselineRun: String?
        var vsBaseline: BenchMetrics.ErrorCounts?
    }

    struct LLMChunk: Codable {
        var index: Int
        var start: Double
        var input: String
        var rawOutput: String?
        var output: String
        var latency: Double
        /// ok | guard-length | guard-script | error
        var outcome: String
        var inputWords: Int
        var changedWords: Int
        var examples: [String]
    }

    struct LLMResult: Codable {
        var serverPath: String
        var modelPath: String
        var modelSizeMB: Double
        var mode: String
        var translateTarget: String
        var inputRun: String
        var expectedLanguage: String?
        var loadSeconds: Double
        var wallSeconds: Double
        var latency: BenchMetrics.LatencyStats
        var peakServerRSSMB: Double
        var chunks: [LLMChunk]
        var processed: Int
        var guardLength: Int
        var guardScript: Int
        var errors: Int
        var changes: BenchMetrics.ErrorCounts
        var chunksChanged: Int
        var vsReference: Quality?
        var inputVsReference: Quality?
    }

    var asrText: String? { asr?.chunks.map(\.text).filter { !$0.isEmpty }.joined(separator: " ") }

    static func load(runDir: String) throws -> BenchRun {
        let url = URL(fileURLWithPath: runDir).appendingPathComponent("run.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BenchRun.self, from: Data(contentsOf: url))
    }
}

// MARK: - Runner

/// Runs speech recognition and/or post-processing over one recording through the app's own
/// path (bundled whisper-server / llama-server, production prompts and guards) and writes a
/// report. Mirrors FileTranscriptionManager.runPipeline, minus the user's replacements
/// dictionary, and sequentially (one chunk at a time) so per-chunk timings are clean.
final class BenchRunner {
    let settings: BenchSettings
    private var config: Config

    init(settings: BenchSettings) {
        self.settings = settings
        var config = Config.load()
        if let p = settings.whisperModel { config.whisperModelPath = p }
        if let p = settings.whisperServer { config.whisperServerPath = p }
        if let p = settings.llmModel { config.llamaModelPath = p }
        if let p = settings.llamaServer { config.llamaServerPath = p }
        self.config = config
    }

    /// Runs the bench and returns the run folder.
    func run() async throws -> URL {
        if settings.runASR { try Self.requirePortFree(8178, what: "whisper-server") }
        if settings.runLLM { try Self.requirePortFree(8179, what: "llama-server") }

        let startedAt = Date()
        var run: BenchRun
        var chunkFiles: [AudioConverter.AudioChunk] = []
        var wavURL: URL?
        defer {
            for c in chunkFiles where c.url != wavURL { try? FileManager.default.removeItem(at: c.url) }
            if let w = wavURL { try? FileManager.default.removeItem(at: w) }
        }

        let machine = BenchRun.Machine(
            chip: Shell.run("/usr/sbin/sysctl", ["-n", "machdep.cpu.brand_string"]).trimmingCharacters(in: .whitespacesAndNewlines),
            ramGB: Int(Config.systemRAMGB),
            macOS: ProcessInfo.processInfo.operatingSystemVersionString)

        // Resolve inputs and the reference before any slow work, so a mismatched reference
        // fails in a second rather than after the whole transcription.
        var inputRun: BenchRun?
        if !settings.runASR {
            let source = try BenchRun.load(runDir: settings.llmInputRun!)
            guard source.asr != nil else { throw BenchError.config("\(settings.llmInputRun!) has no speech-recognition results") }
            inputRun = source
        }
        let reference = try loadReference(
            fileName: inputRun?.audio.fileName ?? ((settings.audioFile ?? "") as NSString).lastPathComponent,
            maxSeconds: inputRun?.audio.maxSeconds ?? settings.maxSeconds)

        if settings.runASR, let file = settings.audioFile {
            let converter = AudioConverter()
            let wav = try await converter.convert(fileURL: URL(fileURLWithPath: file))
            wavURL = wav
            let all = try converter.splitIntoChunks(wavURL: wav)
            chunkFiles = all
            let used = settings.maxSeconds.map { limit in all.filter { $0.startTime < limit } } ?? all
            run = BenchRun(
                label: settings.label ?? defaultLabel(),
                startedAt: startedAt, machine: machine,
                audio: .init(fileName: (file as NSString).lastPathComponent, filePath: file,
                             maxSeconds: settings.maxSeconds,
                             coveredSeconds: used.last?.endTime ?? 0, chunkCount: used.count))
            run.asr = try await runASR(chunks: used)
        } else {
            run = BenchRun(label: settings.label ?? defaultLabel(), startedAt: startedAt,
                           machine: machine, audio: inputRun!.audio)
        }

        if var asr = run.asr {
            if let ref = reference, let text = run.asrText {
                asr.vsReference = quality(reference: ref, hypothesis: text)
            }
            if let baselineDir = settings.baselineRun {
                let base = try BenchRun.load(runDir: baselineDir)
                if base.audio.fileName == run.audio.fileName, base.audio.maxSeconds == run.audio.maxSeconds,
                   let baseText = base.asrText, let text = run.asrText {
                    asr.baselineRun = baselineDir
                    asr.vsBaseline = BenchMetrics.errors(reference: baseText, hypothesis: text)
                } else {
                    asr.baselineRun = "\(baselineDir) (skipped: different file or length)"
                }
            }
            run.asr = asr
        }

        if settings.runLLM {
            let source = inputRun ?? run
            let inputChunks = source.asr!.chunks
            var llm = try await runLLM(
                chunks: inputChunks, expectedLanguage: source.asr!.lockedLanguage,
                inputLabel: inputRun == nil ? "this run" : settings.llmInputRun!)
            if let ref = reference {
                let output = llm.chunks.map(\.output).filter { !$0.isEmpty }.joined(separator: " ")
                llm.vsReference = quality(reference: ref, hypothesis: output)
                if let input = source.asrText { llm.inputVsReference = quality(reference: ref, hypothesis: input) }
            }
            run.llm = llm
        }

        return try write(run)
    }

    // MARK: Speech recognition

    private func runASR(chunks: [AudioConverter.AudioChunk]) async throws -> BenchRun.ASRResult {
        let modelPath = config.whisperModelPath
        let serverPath = config.whisperServerPath
        let encoder = BenchMetrics.coreMLEncoderPath(forModel: modelPath)

        let sampler = RSSSampler(port: 8178)
        sampler.start()
        let transcriber = Transcriber(config: config)
        let loadStart = Date()
        try transcriber.startServer()
        defer { transcriber.stopServer() }
        guard transcriber.isServerRunning else {
            _ = sampler.stop()
            throw BenchError.environment("whisper-server did not start (model \(modelPath)) — see ~/.config/voiceink/voiceink.log")
        }
        let loadSeconds = Date().timeIntervalSince(loadStart)
        transcriber.resetWatchdog()
        let wallStart = Date()

        // Language probes: same policy as FileTranscriptionManager.detectFileLanguage, kept
        // here to record each probe; the production function is also run as a cross-check.
        var probes: [BenchRun.Probe] = []
        var detections: [Transcriber.LanguageDetection] = []
        var locked: String?
        if chunks.count > 1 {
            for chunk in chunks.prefix(20) where detections.count < 6 && locked == nil {
                let peak = AudioRecorder.peakAmplitude(url: chunk.url)
                if peak >= 0 && peak < AudioRecorder.speechFloor { continue }
                guard let d = try? await transcriber.detectLanguage(audioURL: chunk.url, timeout: max(60, chunk.duration * 2)) else { continue }
                detections.append(d)
                probes.append(.init(chunk: chunk.index, language: d.language, probability: d.probability,
                                    hasText: !d.text.isEmpty, confident: Transcriber.isConfident(d)))
                locked = Transcriber.resolveFileLanguage(detections)
            }
        }
        let productionLock = chunks.count > 1
            ? await FileTranscriptionManager.detectFileLanguage(chunks: chunks, transcriber: transcriber)
            : nil

        let timeoutMultiplier: TimeInterval = Config.systemRAMGB <= 8 ? 4 : 2
        var results: [BenchRun.ASRChunk] = []
        for chunk in chunks {
            let peak = Double(AudioRecorder.peakAmplitude(url: chunk.url))
            let t0 = Date()
            var action = "ok"
            var errorText: String?
            var text = ""
            do {
                let timeout = max(60, chunk.duration * timeoutMultiplier)
                text = try await transcriber.transcribe(audioURL: chunk.url, timeout: timeout)
                if let expected = productionLock, !text.isEmpty, !Transcriber.scriptMatches(text, language: expected) {
                    let own = try? await transcriber.detectLanguage(audioURL: chunk.url, timeout: timeout)
                    if let own, !Transcriber.shouldForceExpectedLanguage(chunkDetection: own, expected: expected) {
                        action = "kept-other-language"
                    } else {
                        let retry = (try? await transcriber.transcribe(audioURL: chunk.url, timeout: timeout, languageOverride: expected)) ?? ""
                        if !retry.isEmpty && Transcriber.scriptMatches(retry, language: expected) {
                            text = retry
                            action = "forced-expected"
                        } else {
                            text = ""
                            action = "dropped"
                        }
                    }
                }
                text = Transcriber.stripForeignChars(text.stripCombiningAccents(), language: productionLock)
            } catch {
                action = "failed"
                errorText = "\(error)"
                text = ""
            }
            results.append(.init(index: chunk.index, start: chunk.startTime, end: chunk.endTime, peak: peak,
                                 latency: Date().timeIntervalSince(t0), text: text, action: action, error: errorText))
        }
        let wall = Date().timeIntervalSince(wallStart)
        let covered = chunks.reduce(0) { $0 + $1.duration }
        let silent = results.filter { $0.peak >= 0 && $0.peak < Double(AudioRecorder.speechFloor) }

        return .init(
            serverPath: serverPath, modelPath: modelPath, modelSizeMB: Self.sizeMB(modelPath),
            coreMLEncoder: encoder, coreMLEncoderFound: FileManager.default.fileExists(atPath: encoder),
            loadSeconds: loadSeconds, wallSeconds: wall, realtimeFactor: wall > 0 ? covered / wall : 0,
            latency: BenchMetrics.latency(results.map(\.latency)),
            peakServerRSSMB: sampler.stop(),
            probes: probes, lockedLanguage: locked, productionLockedLanguage: productionLock,
            chunks: results,
            emptyChunks: results.filter { $0.text.isEmpty }.count,
            silentChunks: silent.count,
            silentChunksWithText: silent.filter { !$0.text.isEmpty }.count,
            failedChunks: results.filter { $0.action == "failed" }.count,
            keptOtherLanguage: results.filter { $0.action == "kept-other-language" }.count,
            forcedExpected: results.filter { $0.action == "forced-expected" }.count,
            droppedMismatch: results.filter { $0.action == "dropped" }.count,
            words: results.reduce(0) { $0 + BenchMetrics.words($1.text).count })
    }

    // MARK: Post-processing

    private func runLLM(chunks: [BenchRun.ASRChunk], expectedLanguage: String?, inputLabel: String) async throws -> BenchRun.LLMResult {
        let modelPath = config.llamaModelPath
        let serverPath = config.llamaServerPath
        let target = settings.translateTarget ?? config.translateTarget
        let mode = settings.mode
        // Production file pipeline: script guard only when the mode preserves language.
        let guardLanguage = mode == .translate ? nil : expectedLanguage

        let sampler = RSSSampler(port: 8179)
        sampler.start()
        let client = LlamaClient(serverPath: serverPath, modelPath: modelPath)
        let loadStart = Date()
        do {
            try client.startServer()
        } catch {
            _ = sampler.stop()
            throw BenchError.environment("llama-server did not start (model \(modelPath)): \(error) — see ~/.config/voiceink/voiceink.log")
        }
        defer { client.stopServer() }
        await client.warmup()
        let loadSeconds = Date().timeIntervalSince(loadStart)

        let wallStart = Date()
        var results: [BenchRun.LLMChunk] = []
        var total = BenchMetrics.ErrorCounts()
        for chunk in chunks where !chunk.text.isEmpty {
            let recorder = RecordingProcessor(inner: client)
            let t0 = Date()
            let output = await PostProcessingPipeline.apply(
                rawText: chunk.text, mode: mode, translateTarget: target,
                processor: recorder, expectedScriptLanguage: guardLanguage)
            let latency = Date().timeIntervalSince(t0)
            let outcome: String
            if recorder.failed {
                outcome = "error"
            } else if let raw = recorder.output, output == chunk.text, raw != chunk.text {
                outcome = mode != .translate && raw.count > chunk.text.count * 3 ? "guard-length" : "guard-script"
            } else {
                outcome = "ok"
            }
            let change = BenchMetrics.changes(input: chunk.text, output: output)
            total.substitutions += change.counts.substitutions
            total.deletions += change.counts.deletions
            total.insertions += change.counts.insertions
            total.referenceWords += change.counts.referenceWords
            total.characterErrors += change.counts.characterErrors
            total.referenceCharacters += change.counts.referenceCharacters
            results.append(.init(index: chunk.index, start: chunk.start, input: chunk.text, rawOutput: recorder.output,
                                 output: output, latency: latency, outcome: outcome,
                                 inputWords: change.counts.referenceWords, changedWords: change.counts.errors,
                                 examples: change.examples))
        }
        let wall = Date().timeIntervalSince(wallStart)

        return .init(
            serverPath: serverPath, modelPath: modelPath, modelSizeMB: Self.sizeMB(modelPath),
            mode: mode.rawValue, translateTarget: target, inputRun: inputLabel, expectedLanguage: expectedLanguage,
            loadSeconds: loadSeconds, wallSeconds: wall,
            latency: BenchMetrics.latency(results.map(\.latency)),
            peakServerRSSMB: sampler.stop(),
            chunks: results,
            processed: results.count,
            guardLength: results.filter { $0.outcome == "guard-length" }.count,
            guardScript: results.filter { $0.outcome == "guard-script" }.count,
            errors: results.filter { $0.outcome == "error" }.count,
            changes: total,
            chunksChanged: results.filter { $0.changedWords > 0 }.count)
    }

    // MARK: Reference

    /// The corrected transcript, from VOICEINK_BENCH_REFERENCE or
    /// `<bench>/<recording name>.reference.txt`. Its `# max_seconds:` header must match the
    /// run, otherwise the comparison would score text the run never transcribed.
    private func loadReference(fileName: String, maxSeconds: Double?) throws -> (path: String, text: String)? {
        let stem = (fileName as NSString).deletingPathExtension
        let path = settings.referenceFile
            ?? settings.root.appendingPathComponent("\(stem).reference.txt").path
        guard FileManager.default.fileExists(atPath: path) else {
            if settings.referenceFile != nil { throw BenchError.config("reference not found: \(path)") }
            return nil
        }
        let text = try String(contentsOfFile: path, encoding: .utf8)
        if let header = text.components(separatedBy: .newlines).first(where: { $0.contains("max_seconds:") }) {
            let value = header.components(separatedBy: "max_seconds:").last!.trimmingCharacters(in: .whitespaces)
                .components(separatedBy: .whitespaces).first ?? ""
            let refLimit = value == "full" ? nil : Double(value)
            if refLimit != maxSeconds {
                throw BenchError.config("reference \(path) covers max_seconds=\(value), but this run uses \(maxSeconds.map { String(Int($0)) } ?? "full"). Re-run with the same --minutes.")
            }
        }
        return (path, text)
    }

    private func quality(reference: (path: String, text: String), hypothesis: String) -> BenchRun.Quality? {
        guard let words = BenchMetrics.errors(reference: reference.text, hypothesis: hypothesis),
              let punct = BenchMetrics.punctuation(reference: reference.text, hypothesis: hypothesis) else { return nil }
        return .init(referenceFile: reference.path, words: words, punctuation: punct)
    }

    // MARK: Output

    private func write(_ run: BenchRun) throws -> URL {
        let fm = FileManager.default
        let stamp: String = {
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd-HHmmss"
            return f.string(from: run.startedAt)
        }()
        let safeLabel = run.label.replacingOccurrences(of: "[^A-Za-z0-9._+-]+", with: "_", options: .regularExpression)
        let dir = settings.root.appendingPathComponent("runs/\(stamp)-\(safeLabel)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(run).write(to: dir.appendingPathComponent("run.json"))
        try BenchReport.markdown(run, root: settings.root).write(to: dir.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
        if let asr = run.asr {
            try BenchReport.referenceDraft(run: run, asr: asr, root: settings.root)
                .write(to: dir.appendingPathComponent("reference-draft.txt"), atomically: true, encoding: .utf8)
        }

        // Rebuild the cross-run summary from every run.json under runs/.
        let runsDir = settings.root.appendingPathComponent("runs")
        let all = ((try? fm.contentsOfDirectory(atPath: runsDir.path)) ?? []).sorted().compactMap { name -> (String, BenchRun)? in
            guard let r = try? BenchRun.load(runDir: runsDir.appendingPathComponent(name).path) else { return nil }
            return (name, r)
        }
        try BenchReport.summary(all).write(to: settings.root.appendingPathComponent("SUMMARY.md"), atomically: true, encoding: .utf8)
        // `swift test` does not pass the test's stdout through, so the wrapper script finds
        // the new run folder here.
        try dir.path.write(to: settings.root.appendingPathComponent("LAST_RUN"), atomically: true, encoding: .utf8)
        return dir
    }

    private func defaultLabel() -> String {
        var parts: [String] = []
        if settings.runASR { parts.append(((config.whisperModelPath as NSString).lastPathComponent as NSString).deletingPathExtension) }
        if settings.runLLM { parts.append(((config.llamaModelPath as NSString).lastPathComponent as NSString).deletingPathExtension) }
        return parts.joined(separator: "+")
    }

    // MARK: Helpers

    static func sizeMB(_ path: String) -> Double {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return Double((try? fm.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0) / 1_048_576
        }
        let files = fm.enumerator(atPath: path)?.compactMap { $0 as? String } ?? []
        let bytes = files.reduce(Int64(0)) { sum, rel in
            sum + ((try? fm.attributesOfItem(atPath: path + "/" + rel)[.size] as? NSNumber)?.int64Value ?? 0)
        }
        return Double(bytes) / 1_048_576
    }

    /// The bench starts its own servers on the app's ports. If something already listens
    /// there (normally the running app), the bench would silently talk to THAT server and
    /// measure the wrong model — so refuse instead.
    static func requirePortFree(_ port: Int, what: String) throws {
        let pids = Shell.run("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !pids.isEmpty {
            throw BenchError.environment("port \(port) (\(what)) is in use by pid \(pids.replacingOccurrences(of: "\n", with: ", ")) — quit VoiceInk first")
        }
    }
}

/// Wraps the real LLM client to see its raw output, so guard trips can be told apart from
/// the model returning its input unchanged.
final class RecordingProcessor: LLMProcessor {
    let inner: LLMProcessor
    private(set) var output: String?
    private(set) var failed = false

    init(inner: LLMProcessor) { self.inner = inner }

    func process(text: String, systemPrompt: String) async throws -> String {
        do {
            let r = try await inner.process(text: text, systemPrompt: systemPrompt)
            output = r
            return r
        } catch {
            failed = true
            throw error
        }
    }
}

/// Peak resident memory of the server listening on `port`, sampled every 0.5 s via `ps`.
final class RSSSampler {
    private let port: Int
    private var peakKB = 0
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?

    init(port: Int) { self.port = port }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "voiceink.bench.rss"))
        t.schedule(deadline: .now(), repeating: 0.5)
        t.setEventHandler { [weak self] in self?.sample() }
        t.resume()
        timer = t
    }

    /// Stops sampling and returns the peak in MB.
    func stop() -> Double {
        timer?.cancel()
        timer = nil
        lock.lock(); defer { lock.unlock() }
        return Double(peakKB) / 1024
    }

    private func sample() {
        var kb = 0
        for line in Shell.run("/bin/ps", ["-axo", "rss=,command="]).split(separator: "\n")
        where line.contains("--port \(port)") {
            let first = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1).first
            kb += Int(first ?? "") ?? 0
        }
        lock.lock()
        peakKB = max(peakKB, kb)
        lock.unlock()
    }
}

enum Shell {
    static func run(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }
}
