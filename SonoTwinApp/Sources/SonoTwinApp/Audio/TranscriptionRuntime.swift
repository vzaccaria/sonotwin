import Foundation

actor TranscriptionRuntime {
    struct Settings: Equatable, Sendable {
        let serverURL: URL
        let requestedLanguage: String
        /// How long to wait for `/health` before reporting the host unreachable. Recording waits
        /// for this check, then goes on audio-only if the host does not answer.
        var startupTimeout: TimeInterval = 3
    }

    enum State: String, Codable, Sendable {
        case disabled
        case idle
        case checking
        case ready
        case active
        case lagging
        case draining
        case complete
        case cancelled
        case failed
    }

    struct Snapshot: Equatable, Sendable {
        let state: State
        let serverState: WhisperServerSupervisor.State
        let serverHealthy: Bool
        let bundleURL: URL?
        let transcriptURL: URL?
        let jsonlURL: URL?
        let lastCompletedSequence: Int?
        let backlog: Int
        let lagMilliseconds: Int64
        let error: String?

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
    private var supervisor: WhisperServerSupervisor?
    private var supervisorSettings: Settings?
    private var supervisorGeneration = UUID()
    private var serverState = WhisperServerSupervisor.State.idle
    private var state = State.idle
    private var store: TranscriptSessionStore?
    private var queue: TranscriptionEventQueue?
    private var workerTask: Task<Void, Never>?
    private var sessionDrainTask: Task<Void, Never>?
    private var backlog = 0
    private var lagMilliseconds: Int64 = 0
    private var lastCompletedSequence: Int?
    private var bundleURL: URL?
    private var transcriptURL: URL?
    private var jsonlURL: URL?
    private var sessionError: String?
    private var sessionHadFailure = false
    /// Why the current session stops before its queue is empty, if it does.
    private var interruption: Interruption?

    private enum Interruption {
        /// The user dropped the backlog: keep what is transcribed, never resume.
        case cancel
        /// The app is quitting: keep the backlog on disk so the next launch resumes it.
        case quit
    }

    init(onStatusChange: StatusHandler? = nil) {
        self.onStatusChange = onStatusChange
    }

    func checkServer(settings: Settings) async throws {
        // A check would overwrite the session's state and could replace its server connection.
        guard workerTask == nil, sessionDrainTask == nil else {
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
        guard workerTask == nil, sessionDrainTask == nil else {
            throw RuntimeError.sessionAlreadyActive
        }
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

        try await ensureServer(settings: settings)
        guard let supervisor else {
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
        self.sessionError = nil
        self.sessionHadFailure = false
        self.state = .active
        self.workerTask = Task { [weak self, stream = queue.stream] in
            await self?.consume(stream, store: store, supervisor: supervisor, queue: queue)
        }
        publishSnapshot()
        return sourcePipelines
    }

    @discardableResult
    func recoverSession(
        bundleURL: URL,
        settings: Settings
    ) async throws -> Snapshot {
        guard workerTask == nil, sessionDrainTask == nil else {
            throw RuntimeError.sessionAlreadyActive
        }

        let store = try TranscriptSessionStore.reopen(bundleURL: bundleURL)
        let pendingChunks = try await store.pendingChunks()
        try await ensureServer(settings: settings)
        guard let supervisor else {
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
        self.sessionError = nil
        self.sessionHadFailure = false
        self.state = .active
        self.workerTask = Task { [weak self, stream = queue.stream] in
            await self?.consume(stream, store: store, supervisor: supervisor, queue: queue)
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
        if markDraining {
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
        await supervisor?.stop()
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
        await supervisor?.stop()
        supervisor = nil
        supervisorSettings = nil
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

        if supervisorSettings == settings, let supervisor,
           case .ready = await supervisor.snapshot().state {
            serverState = .ready
            return
        }

        if let supervisor {
            await supervisor.stop()
        }
        let generation = UUID()
        supervisorGeneration = generation

        state = .checking
        sessionError = nil
        publishSnapshot()

        do {
            let newSupervisor = try WhisperServerSupervisor(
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
            supervisor = newSupervisor
            supervisorSettings = settings
            try await newSupervisor.start()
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
        supervisor: WhisperServerSupervisor,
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
                        let inference = chunk.isSilent
                            ? Self.emptyInference(for: chunk)
                            : try await supervisor.transcribe(chunk)
                        _ = try await store.append(inference)
                    }
                    queue.completeChunk()
                    await refreshStoreSnapshot(store)
                } catch {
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

    private func receiveServerSnapshot(
        _ snapshot: WhisperServerSupervisor.Snapshot,
        generation: UUID
    ) {
        guard generation == supervisorGeneration else { return }
        // Snapshots arrive through unordered tasks; a `.starting` after this generation already
        // finished starting is stale.
        switch (serverState, snapshot.state) {
        case (.ready, .starting), (.failed, .starting):
            return
        default:
            break
        }
        serverState = snapshot.state
        if case .failed(let message) = snapshot.state {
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
        if state == .active || state == .lagging {
            state = backlog > 2 || lagMilliseconds > Self.laggingThresholdMilliseconds ? .lagging : .active
        }
        publishSnapshot()
    }

    /// A silent chunk completes like an inference that recognized no speech.
    private static func emptyInference(
        for chunk: TranscriptionChunkPipeline.Chunk
    ) -> WhisperServerSupervisor.Inference {
        WhisperServerSupervisor.Inference(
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
            error: sessionError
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

        var errorDescription: String? {
            switch self {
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
