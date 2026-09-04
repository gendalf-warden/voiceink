import Foundation

/// Manages a bundled llama-server subprocess for LLM punctuation (replaces Ollama dependency)
public class LlamaClient: LLMProcessor {
    private let serverPath: String
    private let modelPath: String
    private let port = 8179
    private let host = "127.0.0.1"
    private var serverProcess: Process?
    public private(set) var isServerRunning = false

    /// Tail of the server's stderr, drained continuously (see `drainStderr`).
    private var stderrTail = ""
    private let stderrLock = NSLock()
    /// Every `load_backend:` line seen so far. Collected across stderr chunks and
    /// reported once the server is up — ggml does not emit them in a single write.
    private var backendLines: [String] = []

    public init(serverPath: String, modelPath: String) {
        self.serverPath = serverPath
        self.modelPath = modelPath
    }

    /// Kill orphaned llama-server processes from previous app sessions. Call at
    /// app launch BEFORE the first `startServer()`. See ProcessHygiene.swift and
    /// `Transcriber.killOrphanedServersAtLaunch` for the full rationale.
    public func killOrphanedServersAtLaunch() {
        ProcessHygiene.killOrphans(
            executablePath: serverPath,
            port: port,
            label: "llama-server"
        )
    }

    public func startServer() throws {
        guard FileManager.default.isExecutableFile(atPath: serverPath) else {
            throw LlamaError.serverNotFound(serverPath)
        }
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw LlamaError.modelNotFound(modelPath)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: serverPath)
        process.arguments = [
            "-m", modelPath,
            "--host", host,
            "--port", String(port),
            "-ngl", "99",        // offload all layers to GPU
            "-t", "4",
        ]
        // ggml scans llama-server's own directory (Resources/) for backend plugins,
        // but that scan only reliably finds the CPU backend: it ranks candidates by
        // their exported `ggml_backend_score`, which `libggml-cpu-apple_*.so` export
        // and `libggml-metal.so` does not. Metal scores 0 and is skipped, silently —
        // llama-server then prints "no usable GPU found", ignores `-ngl 99` above and
        // decodes every token on the CPU. That is ~4x slower per request and is what
        // made file post-processing the bottleneck through 0.5.012–0.5.016.
        //
        // So name the Metal plugin explicitly. GGML_BACKEND_PATH dlopen's one exact
        // FILE (pointing it at a *directory* is what silently loaded nothing before
        // 0.5.012 — see CLAUDE.md "Решённые баги") and is not silent about failures,
        // unlike the scan.
        //
        // Caveat worth knowing: this ADDS to whatever the scan already loaded. On a
        // machine that also has homebrew ggml, the scan can pick up Cellar's Metal
        // plugin too, and then MTL0 is registered twice — llama splits the model
        // across two identical devices and generation collapses to ~22 tok/s, worse
        // than CPU. `reportBackends` warns when it sees that, since it is invisible
        // otherwise.
        var env = ProcessInfo.processInfo.environment
        let metalBackend = URL(fileURLWithPath: serverPath)
            .deletingLastPathComponent()
            .appendingPathComponent("libggml-metal.so")
            .path
        if FileManager.default.fileExists(atPath: metalBackend) {
            env["GGML_BACKEND_PATH"] = metalBackend
        }
        process.environment = env

        let stderrPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe

        try process.run()
        serverProcess = process
        drainStderr(stderrPipe)
        log("LLM server starting on \(host):\(port)...", tag: "Llama")
        log("LLM server path: \(serverPath)", tag: "Llama")
        log("LLM model path: \(modelPath)", tag: "Llama")

        // On low-memory systems give more time for model loading
        let maxAttempts = Config.systemRAMGB < 16 ? 120 : 60  // 60s or 30s
        isServerRunning = waitForServer(maxAttempts: maxAttempts)

        reportBackends()

        if !isServerRunning {
            // Log stderr to help diagnose
            let stderrStr = capturedStderr()
            if !stderrStr.isEmpty {
                let lastLines = stderrStr.components(separatedBy: "\n").suffix(10).joined(separator: "\n")
                log("LLM server stderr:\n\(lastLines)", tag: "Llama")
            }

            // Server didn't become ready — check if process crashed
            if !process.isRunning {
                log("LLM server process crashed (exit code: \(process.terminationStatus))", tag: "Llama")
                serverProcess = nil
            }
            throw LlamaError.serverStartTimeout
        }
    }

    /// Continuously drain the server's stderr.
    ///
    /// Draining is not optional: nothing else reads this pipe, and llama-server logs
    /// every request to it. Once the 64 KB pipe buffer fills, the server blocks in
    /// `write()` and stops answering — on a long file transcription that is hundreds
    /// of requests in.
    ///
    /// While draining we also watch for ggml's `load_backend:` lines and report which
    /// compute backends actually registered. This is the check that was missing when
    /// the Metal plugin silently failed to load and the whole LLM ran on CPU: the
    /// server started fine, `-ngl 99` became a no-op, and nothing anywhere said so.
    private func drainStderr(_ pipe: Pipe) {
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let self else { return }
            guard let chunk = String(data: data, encoding: .utf8) else { return }

            self.stderrLock.lock()
            self.stderrTail = String((self.stderrTail + chunk).suffix(8192))
            self.stderrLock.unlock()

            self.collectBackendLines(in: chunk)
        }
    }

    /// Accumulate ggml's `load_backend:` lines as they arrive.
    ///
    /// These do NOT all land in one stderr chunk: ggml registers the scanned
    /// backends first, then the one named by GGML_BACKEND_PATH, and the writes are
    /// separate. Reporting on the first chunk that mentions `load_backend:` sees
    /// only the CPU backend and wrongly concludes Metal is missing — which is
    /// exactly what 0.5.017 did before this was fixed.
    private func collectBackendLines(in chunk: String) {
        let found = chunk
            .components(separatedBy: "\n")
            .filter { $0.contains("load_backend:") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard !found.isEmpty else { return }
        stderrLock.lock()
        backendLines.append(contentsOf: found)
        stderrLock.unlock()
    }

    /// Log which compute backends registered, once the server is up and all of
    /// ggml's registration output has been written.
    private func reportBackends() {
        stderrLock.lock()
        let lines = backendLines
        stderrLock.unlock()
        guard !lines.isEmpty else { return }

        for line in lines {
            log("ggml \(line)", tag: "Llama")
        }
        // ggml names the Metal backend "MTL". Without it every token is decoded on
        // the CPU — roughly 6x slower per request on Apple silicon.
        let metalLines = lines.filter { $0.contains("MTL") }
        if metalLines.isEmpty {
            log("WARNING: no Metal backend registered — LLM is running on CPU (expect ~6x slower post-processing)", tag: "Llama")
        } else if metalLines.count > 1 {
            // Two Metal plugins registered (ours plus one the directory scan found,
            // typically a homebrew ggml install). llama treats them as two separate
            // devices and splits the model across both — slower than plain CPU.
            log("WARNING: \(metalLines.count) Metal backends registered — llama will split the model across duplicate devices (expect ~4x slower). Another ggml install is on this machine.", tag: "Llama")
        }
    }

    /// The drained tail of stderr, for crash diagnostics.
    private func capturedStderr() -> String {
        stderrLock.lock()
        defer { stderrLock.unlock() }
        return stderrTail
    }

    public func stopServer() {
        if let pipe = serverProcess?.standardError as? Pipe {
            pipe.fileHandleForReading.readabilityHandler = nil
        }
        serverProcess?.terminate()
        serverProcess = nil
        stderrLock.lock()
        backendLines.removeAll()
        stderrLock.unlock()
        isServerRunning = false
        log("LLM server stopped", tag: "Llama")
    }

    /// Run the LLM with the given system prompt on `text`. Returns trimmed output.
    /// The system prompt comes from `PostProcessingMode.systemPrompt(...)`.
    public func process(text: String, systemPrompt: String) async throws -> String {
        let body: [String: Any] = [
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": text],
            ],
            "stream": false,
            "temperature": 0.1,
            "max_tokens": 2048,
        ]

        let (data, response) = try await post(path: "/v1/chat/completions", body: body, timeout: 30)

        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw LlamaError.requestFailed
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any],
              let result = message["content"] as? String else {
            throw LlamaError.invalidResponse
        }

        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func warmup() async {
        guard isServerRunning else {
            log("Skipping warmup — server not running", tag: "Llama")
            return
        }
        let body: [String: Any] = [
            "messages": [["role": "user", "content": "Hello"]],
            "stream": false,
            "max_tokens": 1,
        ]
        do {
            _ = try await post(path: "/v1/chat/completions", body: body, timeout: 60)
            log("LLM model warmed up", tag: "Llama")
        } catch {
            log("LLM warmup failed: \(error.localizedDescription)", tag: "Llama")
            isServerRunning = false
        }
    }

    // MARK: - Private

    private func post(path: String, body: [String: Any], timeout: TimeInterval) async throws -> (Data, URLResponse) {
        let url = URL(string: "http://\(host):\(port)\(path)")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = timeout
        return try await URLSession.shared.data(for: request)
    }

    @discardableResult
    private func waitForServer(maxAttempts: Int = 60) -> Bool {
        let url = URL(string: "http://\(host):\(port)/health")!
        for i in 1...maxAttempts {
            Thread.sleep(forTimeInterval: 0.5)

            // Check if process crashed before polling
            if let proc = serverProcess, !proc.isRunning {
                log("LLM server process died during startup (exit code: \(proc.terminationStatus))", tag: "Llama")
                return false
            }

            var request = URLRequest(url: url)
            request.timeoutInterval = 1

            let semaphore = DispatchSemaphore(value: 0)
            var ready = false

            let task = URLSession.shared.dataTask(with: request) { _, response, _ in
                if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    ready = true
                }
                semaphore.signal()
            }
            task.resume()
            semaphore.wait()

            if ready {
                log("LLM server ready (took \(String(format: "%.1f", Double(i) * 0.5))s)", tag: "Llama")
                return true
            }
        }
        log("LLM server did not become ready in time (\(maxAttempts / 2)s)", tag: "Llama")
        return false
    }

    public enum LlamaError: Error, LocalizedError {
        case serverNotFound(String)
        case modelNotFound(String)
        case serverStartTimeout
        case requestFailed
        case invalidResponse

        public var errorDescription: String? {
            switch self {
            case .serverNotFound(let path): return "llama-server not found at: \(path)"
            case .modelNotFound(let path): return "LLM model not found at: \(path)"
            case .serverStartTimeout: return "LLM server did not become ready in time"
            case .requestFailed: return "LLM request failed"
            case .invalidResponse: return "Invalid response from LLM server"
            }
        }
    }
}
