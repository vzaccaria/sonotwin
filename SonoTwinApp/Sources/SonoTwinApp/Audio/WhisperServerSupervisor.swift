import Foundation

/// Client of the always-on whisper-server on the transcription host (see
/// `remote/sonotwin-whisper`). It checks `/health`, serializes `/inference` requests and
/// tracks whether the host is usable; it never starts or stops the server itself.
actor WhisperServerSupervisor {
    /// Port `remote/sonotwin-whisper` binds by default; used when the host has no port.
    static let defaultPort = 8178

    struct Configuration: Sendable {
        let serverURL: URL
        let requestedLanguage: String
        let startupTimeout: TimeInterval
        let requestTimeout: TimeInterval

        init(
            serverURL: URL,
            requestedLanguage: String = "auto",
            startupTimeout: TimeInterval = 10,
            requestTimeout: TimeInterval = 30
        ) {
            self.serverURL = serverURL
            self.requestedLanguage = requestedLanguage
            self.startupTimeout = startupTimeout
            self.requestTimeout = requestTimeout
        }
    }

    enum State: Equatable, Sendable {
        case idle
        case starting
        case ready
        case stopping
        case stopped
        case failed(String)
    }

    struct Snapshot: Equatable, Sendable {
        let state: State
        let serverURL: URL
        let requestedLanguage: String
        let resolvedLanguage: String?
        let queuedRequestCount: Int
    }

    struct Segment: Equatable, Sendable {
        let startSeconds: Double
        let endSeconds: Double
        let text: String
    }

    struct Inference: Equatable, Sendable {
        let source: TranscriptionSource
        let chunk: TranscriptionChunkPipeline.Chunk
        let language: String
        let durationSeconds: Double
        let text: String
        let segments: [Segment]
    }

    enum SupervisorError: Error, Equatable, LocalizedError {
        case invalidConfiguration(String)
        case unavailableState(String)
        case startupTimedOut(URL, TimeInterval)
        case invalidChunk(String)
        case requestFailed(String)
        case invalidResponse(Int, String)
        case unexpectedTask(String)
        case malformedResponse(String)
        case stopped

        var errorDescription: String? {
            switch self {
            case .invalidConfiguration(let message):
                return "Invalid transcription host configuration: \(message)"
            case .unavailableState(let state):
                return "Transcription host is unavailable while \(state)"
            case .startupTimedOut(let url, let timeout):
                return "Transcription host \(url.absoluteString) did not answer /health within \(Self.seconds(timeout)) s"
            case .invalidChunk(let path):
                return "Only finalized readable WAV chunks can be transcribed: \(path)"
            case .requestFailed(let message):
                return "Whisper inference request failed: \(message)"
            case .invalidResponse(let status, let body):
                return "whisper-server returned HTTP \(status): \(body)"
            case .unexpectedTask(let task):
                return "whisper-server returned the \(task) task instead of transcription"
            case .malformedResponse(let message):
                return "Invalid whisper-server response: \(message)"
            case .stopped:
                return "Transcription was stopped"
            }
        }

        private static func seconds(_ value: TimeInterval) -> String {
            value == value.rounded() ? String(Int(value)) : String(value)
        }
    }

    typealias StateHandler = @Sendable (Snapshot) -> Void

    private struct ServerResponse: Decodable {
        struct ServerSegment: Decodable {
            let start: Double?
            let end: Double?
            let text: String
        }

        let task: String?
        let language: String
        let duration: Double?
        let text: String
        let segments: [ServerSegment]
    }

    private struct PendingInference {
        let chunk: TranscriptionChunkPipeline.Chunk
        let continuation: CheckedContinuation<Inference, Error>
    }

    private let configuration: Configuration
    private let onStateChange: StateHandler?
    private let urlSession: URLSession

    private var state = State.idle
    private var resolvedLanguage: String?
    private var pendingInferences: [PendingInference] = []
    private var inferenceHead = 0
    private var drainTask: Task<Void, Never>?

    /// The whisper-server base URL for a host typed by the user: `host`, `host:port` or a full
    /// `http(s)://` URL. Returns nil when no host can be read from it, or when plain `http`
    /// would carry audio outside the tunnel (see `carriesAudioInsideTunnel`).
    static func serverURL(forHost host: String) -> URL? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard var components = URLComponents(string: withScheme),
              components.scheme == "http" || components.scheme == "https",
              let hostName = components.host, !hostName.isEmpty else {
            return nil
        }
        if components.scheme == "http", !carriesAudioInsideTunnel(hostName) {
            return nil
        }
        if components.port == nil {
            components.port = defaultPort
        }
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// Plain HTTP is accepted only where Tailscale (WireGuard) encrypts the traffic or it never
    /// leaves the machine: Tailscale's 100.64.0.0/10 addresses, `*.ts.net` names, single-label
    /// MagicDNS names, and loopback. Anything else needs `https`.
    static func carriesAudioInsideTunnel(_ host: String) -> Bool {
        let name = host.lowercased()
        if name == "localhost" || name == "127.0.0.1" || name == "::1" || name.hasSuffix(".ts.net") {
            return true
        }
        let octets = name.split(separator: ".").compactMap { UInt8($0) }
        if octets.count == 4, name.split(separator: ".").count == 4 {
            return octets[0] == 100 && (64...127).contains(octets[1])
        }
        return !name.contains(".") && !name.contains(":")
    }

    init(configuration: Configuration, onStateChange: StateHandler? = nil) throws {
        guard !configuration.requestedLanguage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SupervisorError.invalidConfiguration("requestedLanguage must not be empty")
        }
        guard configuration.startupTimeout > 0, configuration.requestTimeout > 0 else {
            throw SupervisorError.invalidConfiguration("timeouts must be positive")
        }

        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.httpMaximumConnectionsPerHost = 1
        sessionConfiguration.timeoutIntervalForRequest = configuration.requestTimeout
        sessionConfiguration.timeoutIntervalForResource = configuration.requestTimeout

        self.configuration = configuration
        self.onStateChange = onStateChange
        self.urlSession = URLSession(configuration: sessionConfiguration)
    }

    /// Waits until the host answers `/health`.
    func start() async throws {
        guard drainTask == nil else {
            throw SupervisorError.unavailableState("finishing queued inference")
        }
        switch state {
        case .idle, .stopped, .failed:
            break
        default:
            throw SupervisorError.unavailableState(stateDescription)
        }

        resolvedLanguage = nil
        transition(to: .starting)
        do {
            try await waitUntilReady()
            transition(to: .ready)
        } catch {
            let supervisorError = error as? SupervisorError
                ?? .requestFailed(error.localizedDescription)
            transition(to: .failed(supervisorError.localizedDescription))
            throw supervisorError
        }
    }

    func transcribe(_ chunk: TranscriptionChunkPipeline.Chunk) async throws -> Inference {
        guard case .ready = state else {
            throw SupervisorError.unavailableState(stateDescription)
        }
        guard chunk.url.pathExtension.lowercased() == "wav",
              FileManager.default.isReadableFile(atPath: chunk.url.path) else {
            throw SupervisorError.invalidChunk(chunk.url.path)
        }

        return try await withCheckedThrowingContinuation { continuation in
            pendingInferences.append(
                PendingInference(chunk: chunk, continuation: continuation)
            )
            if drainTask == nil {
                drainTask = Task { await self.drainInferenceQueue() }
            }
            publishSnapshot()
        }
    }

    /// Fails queued requests and waits for the one in flight; the remote server keeps running.
    func stop() async {
        switch state {
        case .idle, .stopped:
            transition(to: .stopped)
            return
        default:
            break
        }

        transition(to: .stopping)
        failQueuedInferences(with: .stopped)
        let activeDrain = drainTask
        await activeDrain?.value
        transition(to: .stopped)
    }

    func snapshot() -> Snapshot {
        makeSnapshot()
    }

    private var stateDescription: String {
        switch state {
        case .idle: return "idle"
        case .starting: return "starting"
        case .ready: return "ready"
        case .stopping: return "stopping"
        case .stopped: return "stopped"
        case .failed(let message): return "failed: \(message)"
        }
    }

    private func transition(to newState: State) {
        state = newState
        publishSnapshot()
    }

    private func publishSnapshot() {
        onStateChange?(makeSnapshot())
    }

    private func makeSnapshot() -> Snapshot {
        Snapshot(
            state: state,
            serverURL: configuration.serverURL,
            requestedLanguage: configuration.requestedLanguage,
            resolvedLanguage: resolvedLanguage,
            queuedRequestCount: pendingInferences.count - inferenceHead
        )
    }

    private func waitUntilReady() async throws {
        let deadline = Date().addingTimeInterval(configuration.startupTimeout)
        let healthURL = configuration.serverURL.appendingPathComponent("health")

        while Date() < deadline {
            var request = URLRequest(url: healthURL)
            request.timeoutInterval = min(2, configuration.startupTimeout)
            do {
                let (_, response) = try await urlSession.data(for: request)
                if (response as? HTTPURLResponse)?.statusCode == 200 {
                    return
                }
            } catch let error as URLError
                where error.code == .appTransportSecurityRequiresSecureConnection {
                // A policy refusal never resolves by waiting.
                throw SupervisorError.requestFailed(error.localizedDescription)
            } catch {
                // Host down, restarting or still loading the model: retry until the deadline.
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }

        throw SupervisorError.startupTimedOut(configuration.serverURL, configuration.startupTimeout)
    }

    private func drainInferenceQueue() async {
        while inferenceHead < pendingInferences.count {
            guard case .ready = state else {
                failQueuedInferences(with: .unavailableState(stateDescription))
                break
            }

            let pending = pendingInferences[inferenceHead]
            inferenceHead += 1
            publishSnapshot()

            do {
                let result = try await performInference(pending.chunk)
                pending.continuation.resume(returning: result)
            } catch {
                pending.continuation.resume(throwing: error)
                if case .failed = state {
                    failQueuedInferences(
                        with: error as? SupervisorError
                            ?? .requestFailed(error.localizedDescription)
                    )
                    break
                }
            }
        }

        pendingInferences.removeAll(keepingCapacity: true)
        inferenceHead = 0
        drainTask = nil
        publishSnapshot()
    }

    private func performInference(_ chunk: TranscriptionChunkPipeline.Chunk) async throws -> Inference {
        let language = configuration.requestedLanguage
        let boundary = "SonoTwin-\(UUID().uuidString)"
        let audio: Data
        do {
            audio = try Data(contentsOf: chunk.url)
        } catch {
            throw SupervisorError.invalidChunk(chunk.url.path)
        }

        let body = Self.multipartBody(
            boundary: boundary,
            filename: chunk.url.lastPathComponent,
            audio: audio,
            fields: [
                "language": language,
                "no_language_probabilities": "true",
                "response_format": "verbose_json",
                "translate": "false"
            ]
        )
        var urlRequest = URLRequest(url: configuration.serverURL.appendingPathComponent("inference"))
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = configuration.requestTimeout
        urlRequest.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        urlRequest.httpBody = body

        let responseData: Data
        let response: URLResponse
        do {
            (responseData, response) = try await urlSession.data(for: urlRequest)
        } catch {
            let supervisorError = SupervisorError.requestFailed(error.localizedDescription)
            transition(to: .failed(supervisorError.localizedDescription))
            throw supervisorError
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SupervisorError.malformedResponse("missing HTTP response")
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let body = String(decoding: responseData.prefix(1_024), as: UTF8.self)
            throw SupervisorError.invalidResponse(httpResponse.statusCode, body)
        }

        let serverResponse: ServerResponse
        do {
            serverResponse = try JSONDecoder().decode(ServerResponse.self, from: responseData)
        } catch {
            throw SupervisorError.malformedResponse(error.localizedDescription)
        }

        if let task = serverResponse.task?.lowercased(), task != "transcribe" {
            throw SupervisorError.unexpectedTask(task)
        }

        let normalizedText = serverResponse.text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if configuration.requestedLanguage == "auto", resolvedLanguage == nil,
           !serverResponse.language.isEmpty, !normalizedText.isEmpty {
            resolvedLanguage = serverResponse.language
            publishSnapshot()
        }

        return Inference(
            source: chunk.source,
            chunk: chunk,
            language: serverResponse.language,
            durationSeconds: serverResponse.duration ?? 0,
            text: normalizedText,
            segments: serverResponse.segments.compactMap { segment in
                let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let start = segment.start, let end = segment.end,
                      end >= start, !text.isEmpty else {
                    return nil
                }
                return Segment(
                    startSeconds: start,
                    endSeconds: end,
                    text: text
                )
            }
        )
    }

    private func failQueuedInferences(with error: SupervisorError) {
        guard inferenceHead < pendingInferences.count else { return }
        for index in inferenceHead..<pendingInferences.count {
            pendingInferences[index].continuation.resume(throwing: error)
        }
        pendingInferences.removeSubrange(inferenceHead...)
    }

    private static func multipartBody(
        boundary: String,
        filename: String,
        audio: Data,
        fields: [String: String]
    ) -> Data {
        var body = Data()
        body.append(
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(filename)\"\r\nContent-Type: audio/wav\r\n\r\n"
                .data(using: .utf8)!
        )
        body.append(audio)
        body.append("\r\n".data(using: .utf8)!)

        for key in fields.keys.sorted() {
            body.append(
                "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(fields[key]!)\r\n"
                    .data(using: .utf8)!
            )
        }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        return body
    }
}
