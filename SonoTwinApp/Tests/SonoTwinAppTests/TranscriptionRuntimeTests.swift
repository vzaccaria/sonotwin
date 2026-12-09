import Foundation
import Testing
@testable import SonoTwinApp

@Suite
struct TranscriptionRuntimeTests {
    @Test
    func checksServerProcessesBothSourcesAndCompletesSession() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }

        let statuses = RuntimeStatusCollector()
        let runtime = TranscriptionRuntime { statuses.record($0) }
        let settings = fixture.settings()

        try await runtime.checkServer(settings: settings)
        #expect((await runtime.snapshot()).serverHealthy)

        let pipelines = try await runtime.startSession(
            recordingURL: fixture.root.appendingPathComponent("meeting.wav"),
            sources: [.microphone, .system],
            settings: settings
        )
        let samples = stereoPCM(seconds: 1)
        #expect(
            pipelines.append(
                samples,
                source: .microphone,
                firstSampleMilliseconds: 0
            )
        )
        #expect(
            pipelines.append(
                samples,
                source: .system,
                firstSampleMilliseconds: 100
            )
        )

        try await pipelines.finish()
        let draining = await runtime.beginFinishingSession()
        #expect(draining.state == .draining)
        do {
            _ = try await runtime.startSession(
                recordingURL: fixture.root.appendingPathComponent("too-soon.wav"),
                sources: [.microphone],
                settings: settings
            )
            Issue.record("a new session must not replace a draining session")
        } catch {
            #expect(
                error as? TranscriptionRuntime.RuntimeError
                    == .sessionAlreadyActive
            )
        }
        await runtime.finishSession()

        let snapshot = await runtime.snapshot()
        #expect(snapshot.state == .complete)
        #expect(snapshot.serverHealthy)
        #expect(snapshot.backlog == 0)
        #expect(snapshot.lagMilliseconds == 0)
        #expect(snapshot.lastCompletedSequence == 1)
        let transcriptURL = try #require(snapshot.transcriptURL)
        let jsonlURL = try #require(snapshot.jsonlURL)
        let bundleURL = try #require(snapshot.bundleURL)
        #expect(FileManager.default.fileExists(atPath: transcriptURL.path))
        #expect(FileManager.default.fileExists(atPath: jsonlURL.path))
        #expect(!FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent("chunks").path))

        let decoder = JSONDecoder()
        let records = try Data(contentsOf: jsonlURL).split(separator: 0x0A).map {
            try decoder.decode(TranscriptSessionStore.Record.self, from: Data($0))
        }
        #expect(Set(records.map(\.source)) == Set([.microphone, .system]))
        #expect(records.map(\.seq) == [0, 1])
        #expect(records.allSatisfy { $0.text == "prova" })
        #expect(statuses.contains(.checking))
        #expect(statuses.contains(.ready))
        #expect(statuses.contains(.active))
        #expect(statuses.contains(.draining))
        #expect(statuses.contains(.complete))

        await runtime.shutdown()
        #expect((await runtime.snapshot()).serverState == .stopped)
    }

    @Test
    func completesSilentChunksWithoutInference() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }

        let runtime = TranscriptionRuntime()
        let pipelines = try await runtime.startSession(
            recordingURL: fixture.root.appendingPathComponent("meeting.wav"),
            sources: [.microphone, .system],
            settings: fixture.settings()
        )
        #expect(
            pipelines.append(
                Data(count: 48_000 * 2 * MemoryLayout<Int16>.size),
                source: .microphone,
                firstSampleMilliseconds: 0
            )
        )
        #expect(
            pipelines.append(
                stereoPCM(seconds: 1),
                source: .system,
                firstSampleMilliseconds: 0
            )
        )
        try await pipelines.finish()
        await runtime.finishSession()

        let snapshot = await runtime.snapshot()
        #expect(snapshot.state == .complete)
        #expect(snapshot.backlog == 0)
        #expect(snapshot.lagMilliseconds == 0)
        #expect(fixture.inferenceRequestCount == 1)

        let jsonlURL = try #require(snapshot.jsonlURL)
        let records = try Data(contentsOf: jsonlURL).split(separator: 0x0A).map {
            try JSONDecoder().decode(TranscriptSessionStore.Record.self, from: Data($0))
        }
        #expect(records.map(\.source) == [.system])
        #expect(records.map(\.text) == ["prova"])

        let bundleURL = try #require(snapshot.bundleURL)
        let manifest = try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: bundleURL.appendingPathComponent("session.json"))
            ) as? [String: Any]
        )
        #expect(manifest["lifecycle"] as? String == "complete")
        let transcribedChunks = try #require(manifest["transcribedChunks"] as? [String: Int])
        #expect(transcribedChunks == ["microphone": 0, "system": 0])
        await runtime.shutdown()
    }

    @Test
    func resumesPendingChunksAndRepairsTrailingJSONL() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }
        let bundleURL = fixture.root.appendingPathComponent("interrupted.sonotwin")
        let firstChunk = try recoveryChunk(
            bundleURL: bundleURL,
            source: .system,
            sequence: 0,
            startMilliseconds: 0,
            endMilliseconds: 5_000
        )
        let pendingChunk = try recoveryChunk(
            bundleURL: bundleURL,
            source: .system,
            sequence: 1,
            startMilliseconds: 4_000,
            endMilliseconds: 10_000
        )

        do {
            let store = try TranscriptSessionStore(
                configuration: .init(
                    bundleURL: bundleURL,
                    recordingURL: fixture.root.appendingPathComponent("interrupted.wav"),
                    serverURL: fixture.serverURL,
                    requestedLanguage: "auto"
                )
            )
            try await store.markProduced(firstChunk)
            _ = try await store.append(
                .init(
                    source: .system,
                    chunk: firstChunk,
                    language: "english",
                    durationSeconds: 1,
                    text: "first",
                    segments: [.init(startSeconds: 0, endSeconds: 1, text: "first")]
                )
            )
            try await store.markProduced(pendingChunk)
            try await store.setLifecycle(.incomplete, error: "interrupted")
        }

        let jsonlURL = bundleURL.appendingPathComponent("transcript.jsonl")
        let appendHandle = try FileHandle(forWritingTo: jsonlURL)
        try appendHandle.seekToEnd()
        try appendHandle.write(contentsOf: Data("{partial".utf8))
        try appendHandle.close()

        let runtime = TranscriptionRuntime()
        let draining = try await runtime.recoverSession(
            bundleURL: bundleURL,
            settings: fixture.settings()
        )
        #expect(draining.state == .draining)
        await runtime.finishSession()

        let snapshot = await runtime.snapshot()
        #expect(snapshot.state == .complete)
        #expect(snapshot.backlog == 0)
        #expect(snapshot.lastCompletedSequence == 1)
        let repairedJSONL = try Data(contentsOf: jsonlURL)
        let records = try repairedJSONL.split(separator: 0x0A).map {
            try JSONDecoder().decode(TranscriptSessionStore.Record.self, from: Data($0))
        }
        #expect(records.map(\.seq) == [0, 1])
        #expect(records.map(\.chunkSeq) == [0, 1])
        #expect(records.map(\.text) == ["first", "prova"])
        #expect(!String(decoding: repairedJSONL, as: UTF8.self).contains("partial"))
        #expect(!FileManager.default.fileExists(
            atPath: bundleURL.appendingPathComponent("chunks").path
        ))
        await runtime.shutdown()
    }

    @Test
    func cancelDuringDrainKeepsCommittedTranscriptAndDropsTheBacklog() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }
        let bundleURL = try await backlogSession(in: fixture, chunkCount: 20)

        let runtime = TranscriptionRuntime()
        _ = try await runtime.recoverSession(bundleURL: bundleURL, settings: fixture.settings())
        try await Task.sleep(nanoseconds: 400_000_000)
        let started = Date()
        let snapshot = await runtime.cancelSession()

        #expect(Date().timeIntervalSince(started) < 2)
        #expect(snapshot.state == .cancelled)
        #expect(snapshot.backlog == 0)
        let records = try Data(contentsOf: bundleURL.appendingPathComponent("transcript.jsonl"))
            .split(separator: 0x0A)
            .map { try JSONDecoder().decode(TranscriptSessionStore.Record.self, from: Data($0)) }
        #expect(!records.isEmpty)
        #expect(records.count < 20)
        #expect(records.map(\.seq) == Array(0..<records.count))
        #expect(snapshot.lastCompletedSequence == records.count - 1)
        #expect(fixture.inferenceRequestCount == records.count)
        #expect(try manifest(of: bundleURL)["lifecycle"] as? String == "cancelled")
        #expect(!FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent("chunks").path))
        await runtime.shutdown()
    }

    @Test
    func quitStopsWithoutDrainingAndTheNextLaunchResumes() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }
        let bundleURL = try await backlogSession(in: fixture, chunkCount: 20)

        let quitting = TranscriptionRuntime()
        _ = try await quitting.recoverSession(bundleURL: bundleURL, settings: fixture.settings())
        try await Task.sleep(nanoseconds: 400_000_000)
        let started = Date()
        await quitting.shutdown()
        #expect(Date().timeIntervalSince(started) < 2)
        #expect(try manifest(of: bundleURL)["lifecycle"] as? String == "incomplete")
        #expect(FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent("chunks").path))
        #expect(fixture.inferenceRequestCount < 20)

        let relaunched = TranscriptionRuntime()
        _ = try await relaunched.recoverSession(bundleURL: bundleURL, settings: fixture.settings())
        await relaunched.finishSession()
        let snapshot = await relaunched.snapshot()
        #expect(snapshot.state == .complete)
        #expect(snapshot.lastCompletedSequence == 19)
        #expect(fixture.inferenceRequestCount == 20)
        await relaunched.shutdown()
    }

    private static let fastRetry = TranscriptionRuntime.RetryPolicy(
        initialDelay: 0.05,
        maximumDelay: 0.1,
        drainGiveUpAfter: 5,
        rejectedAttempts: 3
    )

    @Test
    func retriesTransientHostFailuresAndCompletes() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }
        let bundleURL = try await backlogSession(in: fixture, chunkCount: 3)
        try fixture.failNextRequests(3)

        let statuses = RuntimeStatusCollector()
        let runtime = TranscriptionRuntime(retryPolicy: Self.fastRetry) { statuses.record($0) }
        _ = try await runtime.recoverSession(bundleURL: bundleURL, settings: fixture.settings())
        await runtime.finishSession()

        let snapshot = await runtime.snapshot()
        #expect(snapshot.state == .complete)
        #expect(snapshot.error == nil)
        #expect(snapshot.lastCompletedSequence == 2)
        #expect(fixture.failedRequestCount == 3)
        #expect(fixture.inferenceRequestCount == 3)
        #expect(statuses.contains(.reconnecting))
        await runtime.shutdown()
    }

    @Test
    func skipsChunksTheHostKeepsRejecting() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }
        let bundleURL = try await backlogSession(in: fixture, chunkCount: 2)
        try fixture.rejectAllRequests()

        let runtime = TranscriptionRuntime(retryPolicy: Self.fastRetry)
        _ = try await runtime.recoverSession(bundleURL: bundleURL, settings: fixture.settings())
        await runtime.finishSession()

        let completed = await runtime.snapshot()
        #expect(completed.state == .complete)
        #expect(completed.skippedChunks == 2)
        #expect(fixture.failedRequestCount == 6)
        let manifest = try manifest(of: bundleURL)
        #expect(manifest["lifecycle"] as? String == "complete")
        let skipped = try #require(manifest["skippedChunks"] as? [[String: Any]])
        #expect(skipped.compactMap { $0["sequence"] as? Int } == [0, 1])
        #expect(skipped.allSatisfy { ($0["reason"] as? String)?.contains("422") == true })
        await runtime.shutdown()
    }

    @Test
    func resumesWithTheSessionsOwnHostAndSkipsSilentChunks() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }
        let bundleURL = try await backlogSession(in: fixture, chunkCount: 2)
        let silent = try recoveryChunk(
            bundleURL: bundleURL,
            source: .system,
            sequence: 2,
            startMilliseconds: 60_000,
            endMilliseconds: 70_000
        )
        try FileManager.default.removeItem(at: silent.url)
        let writer = try WAVWriter(outputPath: silent.url, sampleRate: 16_000, channels: 1)
        writer.appendSamples(Data(count: 10 * 16_000 * 2))
        try writer.finalize()

        // The settings now point elsewhere; the session must still finish on its own host.
        let runtime = TranscriptionRuntime(retryPolicy: Self.fastRetry)
        _ = try await runtime.recoverSession(
            bundleURL: bundleURL,
            settings: .init(
                serverURL: try #require(URL(string: "http://127.0.0.1:9")),
                requestedLanguage: "en",
                startupTimeout: 0.3
            )
        )
        await runtime.finishSession()

        let snapshot = await runtime.snapshot()
        #expect(snapshot.state == .complete)
        #expect(fixture.inferenceRequestCount == 2)
        #expect(fixture.requestedLanguages == ["auto", "auto"])
        #expect(try manifest(of: bundleURL)["transcribedChunks"] as? [String: Int] == ["system": 2])
        await runtime.shutdown()
    }

    @Test
    func keepsTryingForTheFullAllowanceAfterAStopDuringAnOutage() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }
        var policy = Self.fastRetry
        policy.drainGiveUpAfter = 0.8
        let runtime = TranscriptionRuntime(retryPolicy: policy)
        let pipelines = try await runtime.startSession(
            recordingURL: fixture.root.appendingPathComponent("outage.wav"),
            sources: [.system],
            settings: fixture.settings()
        )

        // The host goes down during the recording and stays down past the allowance.
        try fixture.failNextRequests(1_000)
        #expect(pipelines.append(stereoPCM(seconds: 9), source: .system, firstSampleMilliseconds: 0))
        try await Task.sleep(nanoseconds: 1_200_000_000)
        #expect((await runtime.snapshot()).state == .reconnecting)

        try await pipelines.finish()
        let stoppedAt = Date()
        await runtime.finishSession()

        // The allowance runs from the stop, not from the first failure 1.2 s earlier.
        #expect(Date().timeIntervalSince(stoppedAt) >= 0.7)
        #expect((await runtime.snapshot()).state == .failed)
        await runtime.shutdown()
    }

    @Test
    func stopsDrainingWhenTheHostStaysDownAndResumesLater() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }
        let bundleURL = try await backlogSession(in: fixture, chunkCount: 2)
        try fixture.failNextRequests(1_000)

        var policy = Self.fastRetry
        policy.drainGiveUpAfter = 0.3
        let runtime = TranscriptionRuntime(retryPolicy: policy)
        _ = try await runtime.recoverSession(bundleURL: bundleURL, settings: fixture.settings())
        await runtime.finishSession()

        let failed = await runtime.snapshot()
        #expect(failed.state == .failed)
        #expect(failed.error?.contains("unreachable") == true)
        #expect(try manifest(of: bundleURL)["lifecycle"] as? String == "incomplete")
        #expect(FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent("chunks").path))
        await runtime.shutdown()

        try fixture.failNextRequests(0)
        let relaunched = TranscriptionRuntime(retryPolicy: Self.fastRetry)
        _ = try await relaunched.recoverSession(bundleURL: bundleURL, settings: fixture.settings())
        await relaunched.finishSession()
        #expect((await relaunched.snapshot()).state == .complete)
        #expect(fixture.inferenceRequestCount == 2)
        await relaunched.shutdown()
    }

    /// An interrupted session with `chunkCount` produced, untranscribed, non-overlapping chunks.
    private func backlogSession(in fixture: FakeWhisperFixture, chunkCount: Int) async throws -> URL {
        let bundleURL = fixture.root.appendingPathComponent("backlog.sonotwin")
        let store = try TranscriptSessionStore(
            configuration: .init(
                bundleURL: bundleURL,
                recordingURL: fixture.root.appendingPathComponent("backlog.wav"),
                serverURL: fixture.serverURL,
                requestedLanguage: "auto"
            )
        )
        try await store.setLifecycle(.incomplete, error: "interrupted")
        for sequence in 0..<chunkCount {
            _ = try recoveryChunk(
                bundleURL: bundleURL,
                source: .system,
                sequence: sequence,
                startMilliseconds: Int64(sequence) * 30_000,
                endMilliseconds: Int64(sequence) * 30_000 + 30_000
            )
        }
        return bundleURL
    }

    private func manifest(of bundleURL: URL) throws -> [String: Any] {
        try #require(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: bundleURL.appendingPathComponent("session.json"))
            ) as? [String: Any]
        )
    }

    @Test
    func unreachableHostBecomesActionableFailure() async throws {
        let statuses = RuntimeStatusCollector()
        let runtime = TranscriptionRuntime { statuses.record($0) }
        let closedPort = try #require(URL(string: "http://127.0.0.1:9"))

        do {
            try await runtime.checkServer(
                settings: .init(serverURL: closedPort, requestedLanguage: "auto", startupTimeout: 0.3)
            )
            Issue.record("an unreachable host must fail")
        } catch {
            #expect(
                error as? WhisperServerClient.ClientError
                    == .startupTimedOut(closedPort, 0.3)
            )
        }

        let snapshot = await runtime.snapshot()
        #expect(snapshot.state == .failed)
        #expect(!snapshot.serverHealthy)
        #expect(snapshot.error?.contains(closedPort.absoluteString) == true)
        #expect(statuses.contains(.failed))
    }

    @Test
    func failedStartDoesNotReportThePreviousSessionOutputs() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }
        let runtime = TranscriptionRuntime()
        let settings = fixture.settings()

        let pipelines = try await runtime.startSession(
            recordingURL: fixture.root.appendingPathComponent("previous.wav"),
            sources: [.microphone],
            settings: settings
        )
        #expect(pipelines.append(stereoPCM(seconds: 1), source: .microphone, firstSampleMilliseconds: 0))
        try await pipelines.finish()
        await runtime.beginFinishingSession()
        await runtime.finishSession()
        #expect((await runtime.snapshot()).jsonlURL != nil)

        do {
            _ = try await runtime.startSession(
                recordingURL: fixture.root.appendingPathComponent("next.wav"),
                sources: [.microphone],
                settings: .init(
                    serverURL: try #require(URL(string: "http://127.0.0.1:9")),
                    requestedLanguage: "auto",
                    startupTimeout: 0.3
                )
            )
            Issue.record("an unreachable host must fail the new session")
        } catch {}

        let snapshot = await runtime.snapshot()
        #expect(snapshot.state == .failed)
        #expect(snapshot.bundleURL == nil)
        #expect(snapshot.transcriptURL == nil)
        #expect(snapshot.jsonlURL == nil)
        #expect(snapshot.lastCompletedSequence == nil)
        await runtime.shutdown()
    }

    @Test
    func checksConfiguredRealServerHealth() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let host = environment["WHISPER_SERVER_URL"],
              let serverURL = WhisperServerClient.serverURL(forHost: host) else {
            return
        }

        let runtime = TranscriptionRuntime()
        try await runtime.checkServer(
            settings: .init(serverURL: serverURL, requestedLanguage: "auto")
        )
        let snapshot = await runtime.snapshot()
        #expect(snapshot.state == .ready)
        #expect(snapshot.serverState == .ready)
        #expect(snapshot.serverHealthy)
        await runtime.shutdown()
        #expect((await runtime.snapshot()).serverState == .stopped)
    }

    private func recoveryChunk(
        bundleURL: URL,
        source: TranscriptionSource,
        sequence: Int,
        startMilliseconds: Int64,
        endMilliseconds: Int64
    ) throws -> TranscriptionChunkPipeline.Chunk {
        let sourceURL = bundleURL
            .appendingPathComponent("chunks", isDirectory: true)
            .appendingPathComponent(source.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(
            at: sourceURL,
            withIntermediateDirectories: true
        )
        let name = String(
            format: "%06d_%012lld_%012lld.wav",
            sequence,
            startMilliseconds,
            endMilliseconds
        )
        let url = sourceURL.appendingPathComponent(name)
        try Data("RIFF-fake".utf8).write(to: url)
        return .init(
            source: source,
            sequence: sequence,
            startMilliseconds: startMilliseconds,
            endMilliseconds: endMilliseconds,
            url: url
        )
    }

    private func stereoPCM(seconds: Int, sampleRate: Int = 48_000) -> Data {
        let frameCount = seconds * sampleRate
        var data = Data(count: frameCount * 2 * MemoryLayout<Int16>.size)
        data.withUnsafeMutableBytes { rawBuffer in
            let samples = rawBuffer.bindMemory(to: Int16.self)
            for frame in 0..<frameCount {
                let sample = Int16((frame % 200) - 100) * 100
                samples[frame * 2] = sample.littleEndian
                samples[frame * 2 + 1] = sample.littleEndian
            }
        }
        return data
    }
}

private final class RuntimeStatusCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [TranscriptionRuntime.State] = []

    func record(_ snapshot: TranscriptionRuntime.Snapshot) {
        lock.lock()
        states.append(snapshot.state)
        lock.unlock()
    }

    func contains(_ state: TranscriptionRuntime.State) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return states.contains(state)
    }
}
