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
    /// Set once we have seen ggml's backend-registration lines, so the check runs once.
    private var backendsReported = false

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
        // ggml (0.9.11+) discovers backend plugins (.so) by scanning the directory
        // that contains llama-server (Resources/), where build-app.sh places them.
        // We deliberately do NOT set GGML_BACKEND_PATH: it dlopen's one explicit
        // FILE, and it *adds* to whatever the scan already found. On a machine with
        // homebrew ggml installed the scan loads Cellar's libggml-metal.so, so
        // naming ours too registers MTL0 TWICE — llama then splits the model across
        // two identical devices and generation collapses (measured on an M3 Max:
        // 22 tok/s duplicated vs 96 tok/s with a single device). Pointing the same
        // variable at a *directory* is what silently loaded nothing before 0.5.012.
        // See CLAUDE.md "Решённые баги".
        process.environment = ProcessInfo.processInfo.environment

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

            self.reportBackends(in: chunk)
        }
    }

    /// Log the backends ggml registered, and warn when the GPU one is missing.
    private func reportBackends(in chunk: String) {
        let lines = chunk.components(separatedBy: "\n").filter { $0.contains("load_backend:") }
        guard !lines.isEmpty else { return }

        stderrLock.lock()
        let alreadyReported = backendsReported
        backendsReported = true
        stderrLock.unlock()
        guard !alreadyReported else { return }

        for line in lines {
            log("ggml \(line.trimmingCharacters(in: .whitespaces))", tag: "Llama")
        }
        // ggml names the Metal backend "MTL". Without it every token is decoded on
        // the CPU — roughly 4x slower per request on Apple silicon.
        if !lines.contains(where: { $0.contains("MTL") }) {
            log("WARNING: no Metal backend registered — LLM is running on CPU (expect ~4x slower post-processing)", tag: "Llama")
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
        backendsReported = false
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
