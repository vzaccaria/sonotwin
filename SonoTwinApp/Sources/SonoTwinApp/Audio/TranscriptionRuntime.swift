import Foundation

actor TranscriptionRuntime {
    struct Settings: Equatable, Sendable {
        let serverURL: URL
        let requestedLanguage: String
        /// How long to wait for `/health` before reporting the host unreachable. Recording waits
        /// for this check, then goes on audio-only if the host does not answer.
        var startupTimeout: TimeInterval = Settings.defaultStartupTimeout

        static let defaultStartupTimeout: TimeInterval = 3
    }

    enum State: String, Codable, Sendable {
        case idle
        case checking
        case ready
        case active
        case lagging
        /// The host stopped answering; chunks wait on disk and are retried with backoff.
        case reconnecting
        case draining
        case complete
        case cancelled
        case failed
    }

    struct Snapshot: Equatable, Sendable {
        let state: State
        let serverState: WhisperServerClient.State
        let serverHealthy: Bool
        let bundleURL: URL?
        let transcriptURL: URL?
        let jsonlURL: URL?
        let lastCompletedSequence: Int?
        let backlog: Int
        let lagMilliseconds: Int64
        let error: String?
        /// Chunks the host kept rejecting in this session (listed in `session.json`).
        var skippedChunks = 0

        static let idle = Snapshot(
            state: .idle,
            serverState: .idle,
            serverHealthy: false,
            bundleURL: nil,
            transcriptURL: nil,
            jsonlURL: nil,
            lastCompletedSequence: nil,
            backlog: 0,
            lagMilliseconds: 0,
            error: nil
        )
    }

    typealias StatusHandler = @Sendable (Snapshot) -> Void

    /// Lag naturally reaches one cadence while a chunk is in flight; two cadences means falling behind.
    private static let laggingThresholdMilliseconds = 2 * TranscriptionChunkPipeline.defaultCadenceMilliseconds

    private let onStatusChange: StatusHandler?
    private var client: WhisperServerClient?
    private var clientSettings: Settings?
    private var clientGeneration = UUID()
    private var serverState = WhisperServerClient.State.idle
    private var state = State.idle
    private var store: TranscriptSessionStore?
    private var queue: TranscriptionEventQueue?
    private var workerTask: Task<Void, Never>?
    private var sessionDrainTask: Task<Void, Never>?
    private var backlog = 0
    private var lagMilliseconds: Int64 = 0
    private var lastCompletedSequence: Int?
    private var skippedChunks = 0
    private var bundleURL: URL?
    private var transcriptURL: URL?
    private var jsonlURL: URL?
    private var sessionError: String?
    private var sessionHadFailure = false
    /// True once the recording stopped and the session only drains its queue.
    private var sessionFinishing = false
    /// When the recording stopped; the post-stop retry allowance runs from here.
    private var finishingSince: Date?
    /// Set across the awaits of `startSession`/`recoverSession`, so the two cannot interleave
    /// (a start during launch recovery would install a second session).
    private var sessionPreparing = false
    /// Why the current session stops before its queue is empty, if it does.
    private var interruption: Interruption?
    private let retryPolicy: RetryPolicy

    private enum Interruption {
        /// The user dropped the backlog: keep what is transcribed, never resume.
        case cancel
        /// The app is quitting: keep the backlog on disk so the next launch resumes it.
        case quit
    }

    /// How a session rides out a host that stops answering mid-session.
    struct RetryPolicy: Sendable {
        /// First pause after a transient failure; doubles up to `maximumDelay`.
        var initialDelay: TimeInterval = 1
        var maximumDelay: TimeInterval = 30
        /// After the recording stopped, give up once the host has been failing this long; the
        /// session stays incomplete and resumes on the next launch.
        var drainGiveUpAfter: TimeInterval = 120
        /// A chunk the host keeps rejecting (4xx, malformed reply) is skipped after this many
        /// attempts, so it cannot block the rest of the session.
        var rejectedAttempts = 3

        static let standard = RetryPolicy()
    }

    init(retryPolicy: RetryPolicy = .standard, onStatusChange: StatusHandler? = nil) {
        self.retryPolicy = retryPolicy
        self.onStatusChange = onStatusChange
    }

    func checkServer(settings: Settings) async throws {
        // A check would overwrite the session's state and could replace its server connection.
        guard workerTask == nil, sessionDrainTask == nil, !sessionPreparing else {
            throw RuntimeError.sessionAlreadyActive
        }
        try await ensureServer(settings: settings)
        state = .ready
        sessionError = nil
        publishSnapshot()
    }

    func startSession(
        recordingURL: URL,
        sources: Set<TranscriptionSource>,
        settings: Settings
    ) async throws -> SourceTranscriptionPipelines {
        guard workerTask == nil, sessionDrainTask == nil, !sessionPreparing else {
            throw RuntimeError.sessionAlreadyActive
        }
        sessionPreparing = true
        defer { sessionPreparing = false }
        guard !sources.isEmpty else {
            throw RuntimeError.noSources
        }

        // A new session never reports the previous session's outputs, even when it fails to start.
        bundleURL = nil
        transcriptURL = nil
        jsonlURL = nil
        lastCompletedSequence = nil
        backlog = 0
        lagMilliseconds = 0
        skippedChunks = 0

        try await ensureServer(settings: settings)
        guard let client else {
            throw RuntimeError.serverUnavailable
        }

        let bundleURL = Self.availableBundleURL(for: recordingURL)
        let store = try TranscriptSessionStore(
            configuration: .init(
                bundleURL: bundleURL,
                recordingURL: recordingURL,
                serverURL: settings.serverURL,
                requestedLanguage: settings.requestedLanguage
            )
        )
        try await store.setLifecycle(.active)

        let queue = TranscriptionEventQueue { [weak self] depth in
            Task { await self?.updateBacklog(depth) }
        }
        let sourcePipelines = try SourceTranscriptionPipelines(
            configuration: .init(
                rootDirectory: store.chunksURL,
                sources: sources
            ),
            onChunkReady: { queue.yield(.chunk($0)) },
            onFailure: { source, error in
                queue.yield(.sourceFailure(source, error.localizedDescription))
            }
        )

        self.store = store
        self.queue = queue
        self.bundleURL = store.bundleURL
        self.transcriptURL = store.transcriptURL
        self.jsonlURL = store.jsonlURL
        self.backlog = 0
        self.lagMilliseconds = 0
        self.lastCompletedSequence = nil
        self.skippedChunks = 0
        self.sessionError = nil
        self.sessionHadFailure = false
        self.sessionFinishing = false
        self.finishingSince = nil
        self.interruption = nil
        self.state = .active
        self.workerTask = Task { [weak self, stream = queue.stream] in
            await self?.consume(stream, store: store, client: client, queue: queue)
        }
        publishSnapshot()
        return sourcePipelines
    }

    /// Resumes an interrupted session with the host and language it recorded. `settings` is
    /// only the fallback for sessions whose recorded host is missing or no longer allowed.
    @discardableResult
    func recoverSession(
        bundleURL: URL,
        settings: Settings?
    ) async throws -> Snapshot {
        guard workerTask == nil, sessionDrainTask == nil, !sessionPreparing else {
            throw RuntimeError.sessionAlreadyActive
        }
        sessionPreparing = true
        defer { sessionPreparing = false }

        let store = try TranscriptSessionStore.reopen(bundleURL: bundleURL)
        let pendingChunks = try await store.pendingChunks()
        // Finish the session with the host and language it was started with, not whatever the
        // settings say now. The recorded host must still pass today's transport rule (a 0.1.0
        // session may name a LAN host over plain http); otherwise the current host is used.
        let recorded = await store.recordedSettings()
        let recordedURL = recorded.serverURL.flatMap {
            WhisperServerClient.serverURL(forHost: $0.absoluteString)
        }
        guard let serverURL = recordedURL ?? settings?.serverURL else {
            throw RuntimeError.noTranscriptionHost
        }
        let sessionSettings = Settings(
            serverURL: serverURL,
            requestedLanguage: recorded.requestedLanguage,
            startupTimeout: settings?.startupTimeout ?? Settings.defaultStartupTimeout
        )
        try await ensureServer(settings: sessionSettings)
        guard let client else {
            throw RuntimeError.serverUnavailable
        }

        let queue = TranscriptionEventQueue { [weak self] depth in
            Task { await self?.updateBacklog(depth) }
        }
        let storeSnapshot = await store.snapshot()
        self.store = store
        self.queue = queue
        self.bundleURL = storeSnapshot.bundleURL
        self.transcriptURL = storeSnapshot.transcriptURL
        self.jsonlURL = storeSnapshot.jsonlURL
        self.backlog = pendingChunks.count
        self.lagMilliseconds = storeSnapshot.lagMilliseconds
        self.lastCompletedSequence = storeSnapshot.lastSequence
        self.skippedChunks = storeSnapshot.skippedChunkCount
        self.sessionError = nil
        self.sessionHadFailure = false
        self.sessionFinishing = false
        self.finishingSince = nil
        self.interruption = nil
        self.state = .active
        self.workerTask = Task { [weak self, stream = queue.stream] in
            await self?.consume(stream, store: store, client: client, queue: queue)
        }
        for chunk in pendingChunks {
            queue.yield(.chunk(chunk))
        }
        publishSnapshot()
        return beginFinishingSession()
    }

    @discardableResult
    func beginFinishingSession() -> Snapshot {
        guard sessionDrainTask == nil,
              let queue,
              let workerTask,
              let store else {
            return makeSnapshot()
        }

        let markDraining = !sessionHadFailure
        sessionFinishing = true
        finishingSince = Date()
        if markDraining, state != .reconnecting {
            state = .draining
        }
        queue.finish()
        sessionDrainTask = Task { [weak self] in
            if markDraining {
                try? await store.setLifecycle(.draining)
            }
            await workerTask.value
            await self?.completeFinishingSession(queue: queue, store: store)
        }
        publishSnapshot()
        return makeSnapshot()
    }

    func finishSession() async {
        _ = beginFinishingSession()
        let drainTask = sessionDrainTask
        await drainTask?.value
    }

    /// Cancels a session that never recorded anything (its recording failed to start) and
    /// forgets its outputs, whose bundle the caller deletes.
    func discardSession() async -> Snapshot {
        if workerTask != nil {
            await interrupt(.cancel)
        }
        state = .idle
        bundleURL = nil
        transcriptURL = nil
        jsonlURL = nil
        lastCompletedSequence = nil
        skippedChunks = 0
        backlog = 0
        lagMilliseconds = 0
        sessionError = nil
        publishSnapshot()
        return makeSnapshot()
    }

    /// Drops the chunks not yet transcribed and ends the session as cancelled. The request in
    /// flight still completes, so the transcript keeps every chunk sent so far.
    func cancelSession() async -> Snapshot {
        if workerTask != nil {
            await interrupt(.cancel)
        }
        return makeSnapshot()
    }

    private func interrupt(_ reason: Interruption) async {
        interruption = reason
        _ = beginFinishingSession()
        let drainTask = sessionDrainTask
        // Fails queued requests; waits only for the one in flight.
        await client?.stop()
        await drainTask?.value
    }

    private func completeFinishingSession(
        queue: TranscriptionEventQueue,
        store: TranscriptSessionStore
    ) async {
        backlog = queue.depth

        if let interruption {
            self.interruption = nil
            switch interruption {
            case .cancel:
                state = .cancelled
                sessionError = nil
                backlog = 0
                try? await store.setLifecycle(.cancelled)
                try? await store.removeChunks()
            case .quit:
                state = .idle
                try? await store.setLifecycle(.incomplete, error: "Interrupted when SonoTwin quit")
            }
        } else if sessionHadFailure || backlog > 0 {
            state = .failed
            let error = sessionError ?? "Transcription stopped with pending chunks"
            try? await store.setLifecycle(.incomplete, error: error)
        } else {
            state = .complete
            try? await store.setLifecycle(.complete)
            try? await store.removeChunks()
        }
        await refreshStoreSnapshot(store)

        workerTask = nil
        self.queue = nil
        sessionDrainTask = nil
        publishSnapshot()
    }

    /// Stops without draining: a session still in progress resumes on the next launch.
    func shutdown() async {
        if workerTask != nil {
            await interrupt(.quit)
        }
        await client?.stop()
        client = nil
        clientSettings = nil
        serverState = .stopped
        if state != .complete && state != .failed && state != .cancelled {
            state = .idle
        }
        publishSnapshot()
    }

    func snapshot() -> Snapshot {
        makeSnapshot()
    }

    private func ensureServer(settings: Settings) async throws {
        let normalizedLanguage = settings.requestedLanguage
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedLanguage.isEmpty else {
            throw RuntimeError.invalidLanguage
        }

        if clientSettings == settings, let client,
           case .ready = await client.snapshot().state {
            serverState = .ready
            return
        }

        if let client {
            await client.stop()
        }
        let generation = UUID()
        clientGeneration = generation

        state = .checking
        sessionError = nil
        publishSnapshot()

        do {
            let newClient = try WhisperServerClient(
                configuration: .init(
                    serverURL: settings.serverURL,
                    requestedLanguage: normalizedLanguage,
                    startupTimeout: settings.startupTimeout
                ),
                onStateChange: { [weak self] snapshot in
                    Task {
                        await self?.receiveServerSnapshot(
                            snapshot,
                            generation: generation
                        )
                    }
                }
            )
            client = newClient
            clientSettings = settings
            try await newClient.start()
            serverState = .ready
        } catch {
            state = .failed
            serverState = .failed(error.localizedDescription)
            sessionError = error.localizedDescription
            publishSnapshot()
            throw error
        }
    }

    private func consume(
        _ stream: AsyncStream<TranscriptionEventQueue.Event>,
        store: TranscriptSessionStore,
        client: WhisperServerClient,
        queue: TranscriptionEventQueue
    ) async {
        eventLoop: for await event in stream {
            switch event {
            case .sourceFailure(let source, let message):
                sessionHadFailure = true
                sessionError = "\(source.rawValue): \(message)"
                state = .failed
                try? await store.setLifecycle(.failed, error: sessionError)
                publishSnapshot()

            case .chunk(let chunk):
                guard interruption == nil else { break eventLoop }
                do {
                    try await store.markProduced(chunk)
                    if !(await store.isTranscribed(chunk)) {
                        switch await transcribeWithRetry(chunk, client: client) {
                        case .transcribed(let inference):
                            _ = try await store.append(inference)
                        case .rejected(let reason):
                            try await store.skip(chunk, reason: reason)
                        case .interrupted:
                            break eventLoop
                        case .hostUnreachable(let message):
                            sessionHadFailure = true
                            sessionError = message
                            state = .failed
                            try? await store.setLifecycle(.incomplete, error: message)
                            publishSnapshot()
                            break eventLoop
                        }
                    }
                    queue.completeChunk()
                    await refreshStoreSnapshot(store)
                } catch {
                    // Local storage failed: nothing a retry against the host can fix.
                    sessionHadFailure = true
                    sessionError = error.localizedDescription
                    state = .failed
                    try? await store.setLifecycle(.failed, error: sessionError)
                    publishSnapshot()
                    break eventLoop
                }
            }
        }
    }

    private enum ChunkOutcome {
        case transcribed(WhisperServerClient.Inference)
        /// The host answered but kept refusing this chunk.
        case rejected(String)
        case interrupted
        /// The recording stopped and the host stayed unreachable past the drain allowance.
        case hostUnreachable(String)
    }

    /// Sends one chunk, riding out a host that is restarting, asleep or briefly off the
    /// network: transient failures are retried with capped exponential backoff, re-checking
    /// `/health`, for as long as the recording runs.
    private func transcribeWithRetry(
        _ chunk: TranscriptionChunkPipeline.Chunk,
        client: WhisperServerClient
    ) async -> ChunkOutcome {
        if chunk.isSilent {
            return .transcribed(Self.emptyInference(for: chunk))
        }

        var delay = retryPolicy.initialDelay
        var rejections = 0
        while interruption == nil {
            do {
                if case .ready = await client.snapshot().state {} else {
                    try await client.start()
                }
                // A cancel or quit during the health check must not send one more chunk.
                guard interruption == nil else { return .interrupted }
                let inference = try await client.transcribe(chunk)
                serverState = .ready
                if state == .reconnecting {
                    state = sessionFinishing ? .draining : .active
                    sessionError = nil
                    publishSnapshot()
                }
                return .transcribed(inference)
            } catch {
                guard interruption == nil else { return .interrupted }
                serverState = await client.snapshot().state
                let message = error.localizedDescription
                if Self.isTransient(error) {
                    // After a stop, keep trying for the allowance counted from the stop itself,
                    // whenever the outage began.
                    if let stoppedAt = finishingSince,
                       Date().timeIntervalSince(stoppedAt) >= retryPolicy.drainGiveUpAfter {
                        return .hostUnreachable("Transcription host unreachable: \(message)")
                    }
                    state = .reconnecting
                    sessionError = message
                    publishSnapshot()
                    await pause(delay)
                    delay = min(delay * 2, retryPolicy.maximumDelay)
                } else {
                    rejections += 1
                    if rejections >= retryPolicy.rejectedAttempts {
                        return .rejected(message)
                    }
                    await pause(retryPolicy.initialDelay)
                }
            }
        }
        return .interrupted
    }

    /// Network errors, timeouts and server-side errors clear up on their own; a 4xx or a reply
    /// that does not parse will not.
    private static func isTransient(_ error: Error) -> Bool {
        switch error as? WhisperServerClient.ClientError {
        case .requestFailed, .startupTimedOut, .unavailableState, .stopped:
            return true
        case .invalidResponse(let status, _):
            // 408 timeout and 429 too-many-requests clear up on their own like 5xx.
            return status >= 500 || status == 408 || status == 429
        default:
            return false
        }
    }

    /// Sleeps in short steps so a cancel or quit is not held up by a long backoff.
    private func pause(_ seconds: TimeInterval) async {
        let deadline = Date().addingTimeInterval(seconds)
        while interruption == nil, Date() < deadline {
            let step = min(0.25, deadline.timeIntervalSinceNow)
            guard step > 0 else { break }
            try? await Task.sleep(nanoseconds: UInt64(step * 1_000_000_000))
        }
    }

    private func receiveServerSnapshot(
        _ snapshot: WhisperServerClient.Snapshot,
        generation: UUID
    ) {
        guard generation == clientGeneration else { return }
        // Snapshots arrive through unordered tasks; a `.starting` after this generation already
        // finished starting is stale.
        switch (serverState, snapshot.state) {
        case (.ready, .starting), (.failed, .starting):
            return
        default:
            break
        }
        serverState = snapshot.state
        // During a session the retry loop owns the session state; a failed request only means
        // "reconnecting" there.
        if case .failed(let message) = snapshot.state, workerTask == nil {
            sessionError = message
            state = .failed
        }
        publishSnapshot()
    }

    private func updateBacklog(_ depth: Int) {
        backlog = depth
        if state == .active || state == .lagging {
            state = depth > 2 || lagMilliseconds > Self.laggingThresholdMilliseconds ? .lagging : .active
        }
        publishSnapshot()
    }

    private func refreshStoreSnapshot(_ store: TranscriptSessionStore) async {
        let snapshot = await store.snapshot()
        bundleURL = snapshot.bundleURL
        transcriptURL = snapshot.transcriptURL
        jsonlURL = snapshot.jsonlURL
        lastCompletedSequence = snapshot.lastSequence
        lagMilliseconds = snapshot.lagMilliseconds
        skippedChunks = snapshot.skippedChunkCount
        if state == .active || state == .lagging {
            state = backlog > 2 || lagMilliseconds > Self.laggingThresholdMilliseconds ? .lagging : .active
        }
        publishSnapshot()
    }

    /// A silent chunk completes like an inference that recognized no speech.
    private static func emptyInference(
        for chunk: TranscriptionChunkPipeline.Chunk
    ) -> WhisperServerClient.Inference {
        WhisperServerClient.Inference(
            source: chunk.source,
            chunk: chunk,
            language: "",
            durationSeconds: Double(chunk.endMilliseconds - chunk.startMilliseconds) / 1_000,
            text: "",
            segments: []
        )
    }

    private func publishSnapshot() {
        onStatusChange?(makeSnapshot())
    }

    private func makeSnapshot() -> Snapshot {
        Snapshot(
            state: state,
            serverState: serverState,
            serverHealthy: serverState == .ready,
            bundleURL: bundleURL,
            transcriptURL: transcriptURL,
            jsonlURL: jsonlURL,
            lastCompletedSequence: lastCompletedSequence,
            backlog: backlog,
            lagMilliseconds: lagMilliseconds,
            error: sessionError,
            skippedChunks: skippedChunks
        )
    }

    private static func availableBundleURL(for recordingURL: URL) -> URL {
        let baseURL = recordingURL.deletingPathExtension()
        let preferred = baseURL.appendingPathExtension("sonotwin")
        guard FileManager.default.fileExists(atPath: preferred.path) else {
            return preferred
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return baseURL
            .appendingPathExtension(formatter.string(from: Date()))
            .appendingPathExtension("sonotwin")
    }

    enum RuntimeError: Error, Equatable, LocalizedError {
        case sessionAlreadyActive
        case noSources
        case invalidLanguage
        case serverUnavailable
        case noTranscriptionHost

        var errorDescription: String? {
            switch self {
            case .noTranscriptionHost:
                return "Enter the transcription host to resume the interrupted transcript"
            case .sessionAlreadyActive:
                return "A transcription session is already active"
            case .noSources:
                return "At least one transcription source must be selected"
            case .invalidLanguage:
                return "Transcription language must not be empty"
            case .serverUnavailable:
                return "whisper-server is unavailable"
            }
        }
    }
}

final class TranscriptionEventQueue: @unchecked Sendable {
    enum Event: Sendable {
        case chunk(TranscriptionChunkPipeline.Chunk)
        case sourceFailure(TranscriptionSource, String)
    }

    let stream: AsyncStream<Event>

    private let continuation: AsyncStream<Event>.Continuation
    private let onDepthChange: @Sendable (Int) -> Void
    private let lock = NSLock()
    private var pendingChunks = 0
    private var finished = false

    init(onDepthChange: @escaping @Sendable (Int) -> Void) {
        let pair = AsyncStream<Event>.makeStream(bufferingPolicy: .unbounded)
        self.stream = pair.stream
        self.continuation = pair.continuation
        self.onDepthChange = onDepthChange
    }

    var depth: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingChunks
    }

    func yield(_ event: Event) {
        var depth: Int?
        lock.lock()
        if !finished, case .chunk = event {
            pendingChunks += 1
            depth = pendingChunks
        }
        let shouldYield = !finished
        lock.unlock()

        if shouldYield {
            continuation.yield(event)
        }
        if let depth {
            onDepthChange(depth)
        }
    }

    func completeChunk() {
        lock.lock()
        pendingChunks = max(0, pendingChunks - 1)
        let depth = pendingChunks
        lock.unlock()
        onDepthChange(depth)
    }

    func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        continuation.finish()
    }
}
