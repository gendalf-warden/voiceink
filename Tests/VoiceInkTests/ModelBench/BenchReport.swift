import Foundation

/// Human-readable output of the model bench: per-run report.md, the cross-run SUMMARY.md and
/// the reference draft to correct by hand.
enum BenchReport {

    // MARK: Formatting

    static func pct(_ x: Double) -> String { String(format: "%.1f%%", x * 100) }
    static func num(_ x: Double) -> String { String(format: "%.2f", x) }
    static func secs(_ x: Double) -> String { String(format: "%.2f s", x) }
    static func mb(_ x: Double) -> String { x >= 1024 ? String(format: "%.1f GB", x / 1024) : String(format: "%.0f MB", x) }
    static func clock(_ t: Double) -> String {
        let s = Int(t.rounded(.down))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
    static func file(_ path: String) -> String { (path as NSString).lastPathComponent }
    static func length(_ audio: BenchRun.AudioInfo) -> String {
        audio.maxSeconds == nil ? "full \(clock(audio.coveredSeconds))" : "first \(clock(audio.coveredSeconds))"
    }

    // MARK: report.md

    static func markdown(_ run: BenchRun, root: URL = BenchSettings.defaultRoot) -> String {
        let date = ISO8601DateFormatter.string(from: run.startedAt, timeZone: .current, formatOptions: [.withFullDate, .withTime, .withColonSeparatorInTime, .withSpaceBetweenDateAndTime])
        var md = """
        # Model bench — \(run.label)

        \(date) · \(run.machine.chip), \(run.machine.ramGB) GB RAM · \(run.machine.macOS)
        Recording: \(run.audio.fileName) — \(length(run.audio)) (\(run.audio.chunkCount) chunks)

        """

        if let a = run.asr {
            let probes = a.probes.map {
                "chunk \($0.chunk) \($0.language.isEmpty ? "?" : $0.language) \(num($0.probability))\($0.confident ? "" : " (ignored)")"
            }.joined(separator: ", ")
            let lockNote = a.lockedLanguage == a.productionLockedLanguage ? "same in production code" : "**production code locked \(a.productionLockedLanguage ?? "none")**"
            md += """

            ## Speech recognition
            - Model: `\(file(a.modelPath))` (\(mb(a.modelSizeMB))) — CoreML encoder \(a.coreMLEncoderFound ? "found" : "**missing**") (`\(file(a.coreMLEncoder))`)
            - Server: `\(a.serverPath)`
            - Load \(secs(a.loadSeconds)); transcription \(secs(a.wallSeconds)) = **\(String(format: "%.1f", a.realtimeFactor))× realtime**; per chunk p50 \(secs(a.latency.p50)), p95 \(secs(a.latency.p95)), max \(secs(a.latency.max))
            - Peak server memory: \(mb(a.peakServerRSSMB))
            - Language: locked **\(a.lockedLanguage ?? "none")** (\(lockNote)). Probes: \(probes.isEmpty ? "none" : probes)
            - Chunks: \(a.chunks.count) · empty \(a.emptyChunks) · silent \(a.silentChunks) (with text: \(a.silentChunksWithText)) · failed \(a.failedChunks) · other language kept \(a.keptOtherLanguage) · forced to expected \(a.forcedExpected) · dropped \(a.droppedMismatch)
            - Words: \(a.words)

            """
            if let q = a.vsReference {
                md += "- **vs reference**: WER **\(pct(q.words.wordErrorRate))** (sub \(q.words.substitutions), del \(q.words.deletions), ins \(q.words.insertions) of \(q.words.referenceWords) words) · CER \(pct(q.words.characterErrorRate)) · punctuation F1 \(num(q.punctuation.overall.f1)) (commas \(num(q.punctuation.comma.f1)), sentence ends \(num(q.punctuation.stop.f1)))\n"
            } else {
                md += "- vs reference: none yet — correct `reference-draft.txt` from this folder and save it as `\(root.path)/\((run.audio.fileName as NSString).deletingPathExtension).reference.txt`\n"
            }
            if let base = a.baselineRun {
                if let b = a.vsBaseline {
                    md += "- vs baseline `\(file(base))`: \(pct(b.wordErrorRate)) of words differ (sub \(b.substitutions), del \(b.deletions), ins \(b.insertions))\n"
                } else {
                    md += "- vs baseline: \(base)\n"
                }
            }
            let bad = a.chunks.filter { $0.action != "ok" }
            if !bad.isEmpty {
                md += "\n### Chunks that needed attention\n"
                for c in bad {
                    md += "- [\(clock(c.start))] chunk \(c.index): \(c.action)\(c.error.map { " — \($0)" } ?? "")\n"
                }
            }
        }

        if let l = run.llm {
            let translate = l.mode == PostProcessingModeName.translate
            md += """

            ## Cleanup model (\(l.mode)\(translate ? " → \(l.translateTarget)" : ""))
            - Model: `\(file(l.modelPath))` (\(mb(l.modelSizeMB)))
            - Server: `\(l.serverPath)`
            - Input: \(l.inputRun); expected language \(l.expectedLanguage ?? "none")
            - Load \(secs(l.loadSeconds)); \(l.processed) chunks in \(secs(l.wallSeconds)); per chunk p50 \(secs(l.latency.p50)), p95 \(secs(l.latency.p95)), max \(secs(l.latency.max))
            - Peak server memory: \(mb(l.peakServerRSSMB))
            - Reverted by the app's guards: too long \(l.guardLength), changed language \(l.guardScript); errors \(l.errors)

            """
            if translate {
                md += "- Changed words: not meaningful for translation\n"
            } else {
                md += "- **Changed words: \(pct(l.changes.wordErrorRate))** (\(l.changes.errors) of \(l.changes.referenceWords): sub \(l.changes.substitutions), del \(l.changes.deletions), ins \(l.changes.insertions)) in \(l.chunksChanged) of \(l.processed) chunks\n"
            }
            if let q = l.vsReference {
                let input = l.inputVsReference
                md += "- **vs reference**: punctuation F1 **\(num(q.punctuation.overall.f1))** (ASR input \(input.map { num($0.punctuation.overall.f1) } ?? "?")) — commas \(num(q.punctuation.comma.f1)), sentence ends \(num(q.punctuation.stop.f1)) · WER \(pct(q.words.wordErrorRate)) (ASR input \(input.map { pct($0.words.wordErrorRate) } ?? "?"))\n"
            } else {
                md += "- vs reference: none yet (see the speech-recognition section)\n"
            }
            let top = l.chunks.filter { $0.changedWords > 0 }.sorted { $0.changedWords > $1.changedWords }.prefix(10)
            if !top.isEmpty && !translate {
                md += "\n### Largest changes\n"
                for c in top {
                    md += "- [\(clock(c.start))] chunk \(c.index): \(c.changedWords)/\(c.inputWords) words — \(c.examples.joined(separator: " · "))\n"
                }
            }
            let reverted = l.chunks.filter { $0.outcome != "ok" }
            if !reverted.isEmpty {
                md += "\n### Reverted or failed\n"
                for c in reverted {
                    md += "- [\(clock(c.start))] chunk \(c.index): \(c.outcome)\n"
                }
            }
        }
        return md
    }

    // MARK: SUMMARY.md

    static func summary(_ runs: [(name: String, run: BenchRun)]) -> String {
        var md = """
        # Model bench — all runs

        Regenerated after every run. Per-run details: `runs/<run>/report.md`.
        WER/CER/F1 need `<recording>.reference.txt` next to this file.

        ## Speech recognition

        | Run | Machine | Model | Length | WER | CER | Punct F1 | × realtime | p50 / chunk | Memory | Language | Empty / failed |
        |---|---|---|---|---|---|---|---|---|---|---|---|

        """
        for (name, r) in runs {
            guard let a = r.asr else { continue }
            let q = a.vsReference
            md += "| \(name) | \(r.machine.chip) \(r.machine.ramGB) GB | \(file(a.modelPath)) | \(length(r.audio)) | \(q.map { pct($0.words.wordErrorRate) } ?? "—") | \(q.map { pct($0.words.characterErrorRate) } ?? "—") | \(q.map { num($0.punctuation.overall.f1) } ?? "—") | \(String(format: "%.1f", a.realtimeFactor)) | \(secs(a.latency.p50)) | \(mb(a.peakServerRSSMB)) | \(a.lockedLanguage ?? "none") | \(a.emptyChunks) / \(a.failedChunks) |\n"
        }
        md += """

        ## Cleanup model

        | Run | Machine | Model | Mode | Length | Changed words | Punct F1 (input → output) | WER (input → output) | Reverted / errors | p50 / chunk | Memory |
        |---|---|---|---|---|---|---|---|---|---|---|

        """
        for (name, r) in runs {
            guard let l = r.llm else { continue }
            let q = l.vsReference, i = l.inputVsReference
            let f1 = q.map { "\(i.map { num($0.punctuation.overall.f1) } ?? "?") → \(num($0.punctuation.overall.f1))" } ?? "—"
            let wer = q.map { "\(i.map { pct($0.words.wordErrorRate) } ?? "?") → \(pct($0.words.wordErrorRate))" } ?? "—"
            let changed = l.mode == PostProcessingModeName.translate ? "n/a" : pct(l.changes.wordErrorRate)
            md += "| \(name) | \(r.machine.chip) \(r.machine.ramGB) GB | \(file(l.modelPath)) | \(l.mode) | \(length(r.audio)) | \(changed) | \(f1) | \(wer) | \(l.guardLength + l.guardScript) / \(l.errors) | \(secs(l.latency.p50)) | \(mb(l.peakServerRSSMB)) |\n"
        }
        return md
    }

    // MARK: reference draft

    static func referenceDraft(run: BenchRun, asr: BenchRun.ASRResult, root: URL = BenchSettings.defaultRoot) -> String {
        let stem = (run.audio.fileName as NSString).deletingPathExtension
        var text = """
        # VoiceInk bench reference — \(run.audio.fileName)
        # max_seconds: \(run.audio.maxSeconds.map { String(Int($0)) } ?? "full")
        # Correct the words AND the punctuation while listening to the recording.
        # Lines starting with # are ignored, and so are the [m:ss] chunk markers (keep them to find your place).
        # Save the corrected file as: \(root.path)/\(stem).reference.txt

        """
        for c in asr.chunks {
            text += "[\(clock(c.start))] \(c.text)\n"
        }
        return text
    }
}

/// Raw values of PostProcessingMode used in run.json (kept as strings so old runs stay readable).
enum PostProcessingModeName {
    static let translate = "translate"
}
