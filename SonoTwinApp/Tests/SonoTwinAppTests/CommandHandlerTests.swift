import Foundation
import Testing
@testable import SonoTwinApp

@Suite
struct CommandHandlerTests {
    @Test @MainActor
    func statusExposesTheSameTranscriptionSnapshotUsedByTheUI() async throws {
        let defaults = temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName(defaults)) }
        let state = RecordingState(userDefaults: defaults)
        state.transcriptionEnabled = true
        state.transcriptionHost = "mini:8178"
        state.updateTranscriptionStatus(
            .init(
                state: .lagging,
                serverState: .ready,
                serverHealthy: true,
                bundleURL: URL(fileURLWithPath: "/tmp/meeting.sonotwin"),
                transcriptURL: URL(fileURLWithPath: "/tmp/meeting.sonotwin/transcript.txt"),
                jsonlURL: URL(fileURLWithPath: "/tmp/meeting.sonotwin/transcript.jsonl"),
                lastCompletedSequence: 12,
                backlog: 3,
                lagMilliseconds: 11_500,
                error: nil
            )
        )

        let responseData = await CommandHandler(recordingState: state).handle(
            Data(#"{"action":"status"}"#.utf8)
        )
        let response = try JSONDecoder().decode(CommandHandler.Response.self, from: responseData)

        #expect(response.success)
        #expect(!response.recording)
        #expect(response.transcription.enabled)
        #expect(response.transcription.state == .lagging)
        #expect(response.transcription.serverState == "ready")
        #expect(response.transcription.serverHealthy)
        #expect(response.transcription.host == "mini:8178")
        #expect(response.transcription.transcriptPath == "/tmp/meeting.sonotwin/transcript.txt")
        #expect(response.transcription.lastCompletedSequence == 12)
        #expect(response.transcription.backlog == 3)
        #expect(response.transcription.lagMilliseconds == 11_500)
    }

    @Test @MainActor
    func startCommandAppliesTranscriptionConfigurationBeforeRecording() async throws {
        let defaults = temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName(defaults)) }
        let state = RecordingState(userDefaults: defaults)
        let command = Data(
            #"{"action":"start","transcription":true,"transcriptionHost":"100.97.172.27","language":"it"}"#.utf8
        )

        let responseData = await CommandHandler(recordingState: state).handle(command)
        let response = try JSONDecoder().decode(CommandHandler.Response.self, from: responseData)

        #expect(!response.success)
        #expect(response.error == "Recording engine not initialized")
        #expect(state.transcriptionEnabled)
        #expect(state.transcriptionHost == "100.97.172.27")
        #expect(state.transcriptionLanguage == "it")
    }

    /// The setup's capture test is not a recording: a start during it is refused, and it
    /// changes neither the settings nor the last recording's status.
    @Test @MainActor
    func theSetupCaptureTestBlocksStartsAndLeavesTheRecordingStatusAlone() async throws {
        let defaults = temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName(defaults)) }
        let state = RecordingState(userDefaults: defaults)
        let engine = RecordingEngineStub()
        state.setRecordingEngine(engine)
        state.transcriptionEnabled = true
        state.recordSystemAudio = false
        let handler = CommandHandler(recordingState: state)

        let test = Task { try await state.runCaptureTest(seconds: 1) }
        try await Task.sleep(for: .milliseconds(200))
        let refused = try JSONDecoder().decode(
            CommandHandler.Response.self,
            from: await handler.handle(Data(#"{"action":"start","output":"/tmp/never.wav"}"#.utf8))
        )
        _ = try await test.value

        #expect(!refused.success)
        #expect(refused.error == "The setup test recording is in progress")
        #expect(state.transcriptionEnabled)
        #expect(!state.recordSystemAudio)
        #expect(state.outputPath == nil)
        #expect(state.lastStop == nil)
        #expect(await engine.counts() == .init(starts: 1, stops: 1))
        #expect(state.canStartRecording)
    }

    @Test @MainActor
    func startWithoutDurationRecordsUntilStoppedAfterATimedRecording() async throws {
        let defaults = temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName(defaults)) }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("CommandHandlerDurationTests-\(UUID().uuidString).wav")
        let engine = RecordingEngineStub()
        let state = RecordingState(userDefaults: defaults)
        state.transcriptionEnabled = false
        state.setRecordingEngine(engine)
        let handler = CommandHandler(recordingState: state)

        _ = await handler.handle(Data(#"{"action":"start","duration":180,"output":"\#(output.path)"}"#.utf8))
        let timedDuration = state.duration
        _ = await handler.handle(Data(#"{"action":"stop"}"#.utf8))
        try? FileManager.default.removeItem(at: output)
        _ = await handler.handle(Data(#"{"action":"start","output":"\#(output.path)"}"#.utf8))
        let untimedDuration = state.duration
        _ = await handler.handle(Data(#"{"action":"stop"}"#.utf8))

        #expect(timedDuration == 180)
        #expect(untimedDuration == nil)
        #expect(await engine.counts().starts == 2)
    }

    @Test @MainActor
    func statusSaysWhyAndWhenTheLastRecordingStopped() async throws {
        let defaults = temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName(defaults)) }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("CommandHandlerStopReasonTests-\(UUID().uuidString).wav")
        let state = RecordingState(userDefaults: defaults)
        state.transcriptionEnabled = false
        state.setRecordingEngine(RecordingEngineStub())
        let handler = CommandHandler(recordingState: state)

        let before = try JSONDecoder().decode(
            CommandHandler.Response.self,
            from: await handler.handle(Data(#"{"action":"status"}"#.utf8))
        )
        #expect(before.stoppedReason == nil)

        let started = Date()
        _ = await handler.handle(Data(#"{"action":"start","output":"\#(output.path)"}"#.utf8))
        let recording = try JSONDecoder().decode(
            CommandHandler.Response.self,
            from: await handler.handle(Data(#"{"action":"status"}"#.utf8))
        )
        #expect(recording.stoppedReason == nil)

        _ = await handler.handle(Data(#"{"action":"stop"}"#.utf8))
        let stopped = try JSONDecoder().decode(
            CommandHandler.Response.self,
            from: await handler.handle(Data(#"{"action":"status"}"#.utf8))
        )
        #expect(stopped.stoppedReason == "requested")
        let stoppedAt = try #require(stopped.stoppedAt.flatMap(ISO8601DateFormatter().date(from:)))
        #expect(abs(stoppedAt.timeIntervalSince(started)) < 5)
    }

    @Test @MainActor
    func stopPublishesFinalizedRecordingWhileTranscriptKeepsDraining() async throws {
        let defaults = temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName(defaults)) }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CommandHandlerStopTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let pipelines = try SourceTranscriptionPipelines(
            configuration: .init(
                rootDirectory: root.appendingPathComponent("chunks"),
                sources: [.microphone]
            )
        )
        let engine = RecordingEngineStub()
        let runtime = TranscriptionRuntimeStub(
            pipelines: pipelines,
            snapshot: .init(
                state: .draining,
                serverState: .ready,
                serverHealthy: true,
                bundleURL: root.appendingPathComponent("meeting.sonotwin"),
                transcriptURL: root.appendingPathComponent("meeting.sonotwin/transcript.txt"),
                jsonlURL: root.appendingPathComponent("meeting.sonotwin/transcript.jsonl"),
                lastCompletedSequence: 7,
                backlog: 4,
                lagMilliseconds: 20_000,
                error: nil
            )
        )
        let state = RecordingState(userDefaults: defaults)
        state.transcriptionEnabled = true
        state.transcriptionHost = "127.0.0.1:9"
        state.setRecordingEngine(engine)
        state.setTranscriptionRuntime(runtime)
        let output = root.appendingPathComponent("meeting.wav")
        try await state.startRecording(outputPath: output)
        let bundleURL = root.appendingPathComponent("meeting.sonotwin")
        #expect(
            defaults.string(forKey: RecordingState.activeTranscriptionBundlePathKey)
                == bundleURL.path
        )

        let stopData = await CommandHandler(recordingState: state).handle(
            Data(#"{"action":"stop"}"#.utf8)
        )
        let stopResponse = try JSONDecoder().decode(
            CommandHandler.Response.self,
            from: stopData
        )

        #expect(stopResponse.success)
        #expect(!stopResponse.recording)
        #expect(stopResponse.outputPath == output.path)
        #expect(stopResponse.transcription.state == .draining)
        #expect(stopResponse.transcription.backlog == 4)
        #expect(!state.isRecording)
        #expect(!state.isStopping)
        #expect(!state.canStartRecording)
        let engineCountsAfterStop = await engine.counts()
        let runtimeCountsAfterStop = await runtime.counts()
        #expect(engineCountsAfterStop == .init(starts: 1, stops: 1))
        #expect(runtimeCountsAfterStop == .init(starts: 1, begins: 1, finishes: 0, cancels: 0))

        let restartData = await CommandHandler(recordingState: state).handle(
            Data(#"{"action":"start","transcription":true}"#.utf8)
        )
        let restartResponse = try JSONDecoder().decode(
            CommandHandler.Response.self,
            from: restartData
        )
        #expect(!restartResponse.success)
        #expect(restartResponse.error == "Previous transcript is still finishing")
        let engineCountsAfterRestart = await engine.counts()
        #expect(engineCountsAfterRestart.starts == 1)

        try await pipelines.finish()
        await state.shutdownTranscription()
        state.updateTranscriptionStatus(
            .init(
                state: .complete,
                serverState: .ready,
                serverHealthy: true,
                bundleURL: bundleURL,
                transcriptURL: bundleURL.appendingPathComponent("transcript.txt"),
                jsonlURL: bundleURL.appendingPathComponent("transcript.jsonl"),
                lastCompletedSequence: 7,
                backlog: 0,
                lagMilliseconds: 0,
                error: nil
            )
        )
        #expect(
            defaults.string(forKey: RecordingState.activeTranscriptionBundlePathKey) == nil
        )
    }

    @Test @MainActor
    func cancelDropsTheDrainAndIsNotResumedOnNextLaunch() async throws {
        let defaults = temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName(defaults)) }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CommandHandlerCancelTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let pipelines = try SourceTranscriptionPipelines(
            configuration: .init(
                rootDirectory: root.appendingPathComponent("chunks"),
                sources: [.microphone]
            )
        )
        let bundleURL = root.appendingPathComponent("meeting.sonotwin")
        let runtime = TranscriptionRuntimeStub(
            pipelines: pipelines,
            snapshot: .init(
                state: .draining,
                serverState: .ready,
                serverHealthy: true,
                bundleURL: bundleURL,
                transcriptURL: bundleURL.appendingPathComponent("transcript.txt"),
                jsonlURL: bundleURL.appendingPathComponent("transcript.jsonl"),
                lastCompletedSequence: 7,
                backlog: 1_873,
                lagMilliseconds: 600_000,
                error: nil
            )
        )
        let state = RecordingState(userDefaults: defaults)
        state.transcriptionEnabled = true
        state.transcriptionHost = "127.0.0.1:9"
        state.setRecordingEngine(RecordingEngineStub())
        state.setTranscriptionRuntime(runtime)
        try await state.startRecording(outputPath: root.appendingPathComponent("meeting.wav"))
        await state.stopRecording()
        #expect(state.canCancelTranscription)
        #expect(defaults.string(forKey: RecordingState.activeTranscriptionBundlePathKey) == bundleURL.path)

        let data = await CommandHandler(recordingState: state).handle(
            Data(#"{"action":"cancelTranscription"}"#.utf8)
        )
        let response = try JSONDecoder().decode(CommandHandler.Response.self, from: data)

        #expect(response.success)
        #expect(response.transcription.state == .cancelled)
        #expect(response.transcription.backlog == 0)
        #expect((await runtime.counts()).cancels == 1)
        #expect(!state.canCancelTranscription)
        #expect(state.canStartRecording)
        #expect(defaults.string(forKey: RecordingState.activeTranscriptionBundlePathKey) == nil)
        try await pipelines.finish()
    }

    @Test @MainActor
    func aFailedStartKeepsTheEarlierUnfinishedSessionResumable() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }
        let defaults = temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName(defaults)) }

        // An earlier session left unfinished, with one chunk still to transcribe.
        let previous = fixture.root.appendingPathComponent("earlier.sonotwin")
        let store = try TranscriptSessionStore(
            configuration: .init(
                bundleURL: previous,
                recordingURL: fixture.root.appendingPathComponent("earlier.wav"),
                serverURL: fixture.serverURL,
                requestedLanguage: "auto"
            )
        )
        try await store.setLifecycle(.incomplete, error: "interrupted")
        let pendingChunk = previous.appendingPathComponent(
            "chunks/system/000000_000000000000_000000010000.wav"
        )
        try FileManager.default.createDirectory(
            at: pendingChunk.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("RIFF".utf8).write(to: pendingChunk)
        defaults.set(previous.path, forKey: RecordingState.activeTranscriptionBundlePathKey)

        let state = RecordingState(userDefaults: defaults)
        state.transcriptionEnabled = true
        state.transcriptionHost = fixture.serverURL.absoluteString
        state.setRecordingEngine(RecordingEngineStub(failStart: true))
        state.setTranscriptionRuntime(TranscriptionRuntime())

        await #expect(throws: (any Error).self) {
            try await state.startRecording(outputPath: fixture.root.appendingPathComponent("next.wav"))
        }

        #expect(defaults.string(forKey: RecordingState.activeTranscriptionBundlePathKey) == previous.path)
        #expect(FileManager.default.fileExists(atPath: pendingChunk.path))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.root.appendingPathComponent("next.sonotwin").path
        ))
        #expect(state.canStartRecording)
        // Status does not point at the discarded session's deleted bundle.
        #expect(state.transcriptionSnapshot.bundleURL == nil)
        #expect(state.transcriptionSnapshot.transcriptURL == nil)
    }

    @Test @MainActor
    func resumesAtLaunchWithTheSessionsHostEvenWhenNoHostIsConfigured() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }
        let defaults = temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName(defaults)) }

        let bundleURL = fixture.root.appendingPathComponent("interrupted.sonotwin")
        let store = try TranscriptSessionStore(
            configuration: .init(
                bundleURL: bundleURL,
                recordingURL: fixture.root.appendingPathComponent("interrupted.wav"),
                serverURL: fixture.serverURL,
                requestedLanguage: "auto"
            )
        )
        try await store.setLifecycle(.incomplete, error: "interrupted")
        let chunk = bundleURL.appendingPathComponent(
            "chunks/system/000000_000000000000_000000010000.wav"
        )
        try FileManager.default.createDirectory(
            at: chunk.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("RIFF".utf8).write(to: chunk)
        defaults.set(bundleURL.path, forKey: RecordingState.activeTranscriptionBundlePathKey)

        let state = RecordingState(userDefaults: defaults)
        state.transcriptionHost = ""
        let runtime = TranscriptionRuntime()
        state.setTranscriptionRuntime(runtime)
        await state.recoverTranscriptionSession()
        await runtime.finishSession()

        #expect(state.transcriptionConfigurationError == nil)
        #expect((await runtime.snapshot()).state == .complete)
        #expect(fixture.inferenceRequestCount == 1)
    }

    @Test @MainActor
    func freshSettingsDefaultToAutomaticLanguageDetection() {
        let defaults = temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName(defaults)) }

        let state = RecordingState(userDefaults: defaults)

        #expect(state.transcriptionLanguage == "auto")
    }

    @Test @MainActor
    func persistsExplicitAndAutomaticLanguageChoices() {
        let defaults = temporaryDefaults()
        defer { defaults.removePersistentDomain(forName: defaultsSuiteName(defaults)) }

        let state = RecordingState(userDefaults: defaults)
        state.transcriptionLanguage = "it"
        #expect(RecordingState(userDefaults: defaults).transcriptionLanguage == "it")

        state.transcriptionLanguage = "auto"
        #expect(RecordingState(userDefaults: defaults).transcriptionLanguage == "auto")
    }

    private func temporaryDefaults() -> UserDefaults {
        let name = "CommandHandlerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.set(name, forKey: "suiteName")
        return defaults
    }

    private func defaultsSuiteName(_ defaults: UserDefaults) -> String {
        defaults.string(forKey: "suiteName")!
    }
}

private actor RecordingEngineStub: RecordingEngineProtocol {
    struct Counts: Equatable, Sendable {
        let starts: Int
        let stops: Int
    }

    private var startCount = 0
    private var stopCount = 0
    private let failStart: Bool

    init(failStart: Bool = false) {
        self.failStart = failStart
    }

    struct StartFailed: Error {}

    func startRecording(
        to outputURL: URL,
        recordSystemAudio: Bool,
        recordMicrophone: Bool,
        microphoneDeviceID: String?,
        transcriptionPipelines: SourceTranscriptionPipelines?
    ) async throws -> String? {
        startCount += 1
        if failStart { throw StartFailed() }
        return nil
    }

    func stopRecording() async -> String? {
        stopCount += 1
        return nil
    }

    func counts() -> Counts {
        Counts(starts: startCount, stops: stopCount)
    }
}

private actor TranscriptionRuntimeStub: TranscriptionRuntimeProtocol {
    struct Counts: Equatable, Sendable {
        let starts: Int
        let begins: Int
        let finishes: Int
        let cancels: Int
    }

    private let pipelines: SourceTranscriptionPipelines
    private var current: TranscriptionRuntime.Snapshot
    private var startCount = 0
    private var beginCount = 0
    private var finishCount = 0
    private var cancelCount = 0

    init(
        pipelines: SourceTranscriptionPipelines,
        snapshot: TranscriptionRuntime.Snapshot
    ) {
        self.pipelines = pipelines
        self.current = snapshot
    }

    func checkServer(settings: TranscriptionRuntime.Settings) async throws {}

    func startSession(
        recordingURL: URL,
        sources: Set<TranscriptionSource>,
        settings: TranscriptionRuntime.Settings
    ) async throws -> SourceTranscriptionPipelines {
        startCount += 1
        return pipelines
    }

    func recoverSession(
        bundleURL: URL,
        settings: TranscriptionRuntime.Settings?
    ) async throws -> TranscriptionRuntime.Snapshot {
        current
    }

    func beginFinishingSession() -> TranscriptionRuntime.Snapshot {
        beginCount += 1
        return current
    }

    func finishSession() async {
        finishCount += 1
    }

    func cancelSession() async -> TranscriptionRuntime.Snapshot {
        cancelCount += 1
        current = .init(
            state: .cancelled,
            serverState: .stopped,
            serverHealthy: false,
            bundleURL: current.bundleURL,
            transcriptURL: current.transcriptURL,
            jsonlURL: current.jsonlURL,
            lastCompletedSequence: current.lastCompletedSequence,
            backlog: 0,
            lagMilliseconds: current.lagMilliseconds,
            error: nil
        )
        return current
    }

    func discardSession() async -> TranscriptionRuntime.Snapshot {
        current
    }

    func snapshot() -> TranscriptionRuntime.Snapshot {
        current
    }

    func shutdown() async {}

    func counts() -> Counts {
        Counts(starts: startCount, begins: beginCount, finishes: finishCount, cancels: cancelCount)
    }
}
