import Foundation
import Testing
@testable import SonoTwinApp

@Suite
struct WhisperServerSupervisorTests {
    @Test
    func startsSerializesSourceTaggedInferenceAndStops() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }

        let states = SupervisorStateCollector()
        let supervisor = try WhisperServerSupervisor(
            configuration: fixture.configuration(),
            onStateChange: { states.record($0.state) }
        )

        try await supervisor.start()
        let ready = await supervisor.snapshot()
        #expect(ready.state == .ready)
        #expect(ready.serverURL == fixture.serverURL)

        let silent = try await supervisor.transcribe(
            fixture.request(named: "silent.wav", source: .system, sequence: 0)
        )
        #expect(silent.text.isEmpty)
        #expect((await supervisor.snapshot()).resolvedLanguage == nil)

        async let microphone = supervisor.transcribe(
            fixture.request(named: "microphone.wav", source: .microphone, sequence: 1)
        )
        async let system = supervisor.transcribe(
            fixture.request(named: "system.wav", source: .system, sequence: 2)
        )
        let results = try await [microphone, system]

        #expect(results.map(\.source) == [.microphone, .system])
        #expect(results.allSatisfy { $0.text == "active=1" })
        #expect(results.allSatisfy { $0.language == "italian" })
        #expect(results.allSatisfy { $0.segments == [.init(startSeconds: 0, endSeconds: 1, text: "prova")] })

        let afterInference = await supervisor.snapshot()
        #expect(afterInference.state == .ready)
        #expect(afterInference.resolvedLanguage == "italian")
        #expect(afterInference.queuedRequestCount == 0)

        let partialRequest = fixture.request(named: "partial.part", source: .microphone, sequence: 3)
        do {
            _ = try await supervisor.transcribe(partialRequest)
            Issue.record("a partial chunk must not be submitted")
        } catch {
            #expect(
                (error as? WhisperServerSupervisor.SupervisorError)
                    == .invalidChunk(partialRequest.url.path)
            )
        }

        await supervisor.stop()
        #expect((await supervisor.snapshot()).state == .stopped)
        #expect(states.contains(.starting))
        #expect(states.contains(.ready))
        #expect(states.contains(.stopping))
        #expect(states.contains(.stopped))
        #expect(fixture.isServerRunning(), "stopping the client must leave the shared server running")
    }

    @Test
    func explicitlyRequestsItalianTranscriptionAndRejectsTranslation() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }

        let supervisor = try WhisperServerSupervisor(
            configuration: fixture.configuration(requestedLanguage: "it")
        )
        try await supervisor.start()
        let italian = try await supervisor.transcribe(
            fixture.request(named: "italian.wav", source: .microphone, sequence: 0)
        )
        #expect(italian.language == "italian")
        #expect(italian.text == "active=1")

        do {
            _ = try await supervisor.transcribe(
                fixture.request(named: "translated.wav", source: .microphone, sequence: 1)
            )
            Issue.record("a translated response must never be accepted as transcription")
        } catch {
            #expect(
                (error as? WhisperServerSupervisor.SupervisorError)
                    == .unexpectedTask("translate")
            )
        }
        #expect(fixture.requestedLanguages == ["it", "it"])
        await supervisor.stop()
    }

    @Test
    func reportsUnreachableHost() async throws {
        let closedPort = try #require(URL(string: "http://127.0.0.1:9"))
        let supervisor = try WhisperServerSupervisor(
            configuration: .init(serverURL: closedPort, startupTimeout: 0.3)
        )

        do {
            try await supervisor.start()
            Issue.record("an unreachable host must fail startup")
        } catch {
            #expect(
                (error as? WhisperServerSupervisor.SupervisorError)
                    == .startupTimedOut(closedPort, 0.3)
            )
        }
        #expect(isFailed((await supervisor.snapshot()).state))
    }

    @Test
    func reportsHostThatNeverBecomesHealthy() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture(neverReady: true)
        defer { fixture.remove() }

        let supervisor = try WhisperServerSupervisor(
            configuration: fixture.configuration(startupTimeout: 0.3)
        )
        do {
            try await supervisor.start()
            Issue.record("a server that never becomes healthy must time out")
        } catch {
            #expect(
                (error as? WhisperServerSupervisor.SupervisorError)
                    == .startupTimedOut(fixture.serverURL, 0.3)
            )
        }
        #expect(isFailed((await supervisor.snapshot()).state))
    }

    @Test
    func failsWhenTheHostDisappearsDuringInference() async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let fixture = try FakeWhisperFixture()
        defer { fixture.remove() }

        let supervisor = try WhisperServerSupervisor(configuration: fixture.configuration())
        try await supervisor.start()

        do {
            _ = try await supervisor.transcribe(
                fixture.request(named: "crash.wav", source: .system, sequence: 0)
            )
            Issue.record("a lost connection must fail inference")
        } catch {
            #expect(error is WhisperServerSupervisor.SupervisorError)
        }
        #expect(isFailed((await supervisor.snapshot()).state))

        do {
            _ = try await supervisor.transcribe(
                fixture.request(named: "after.wav", source: .system, sequence: 1)
            )
            Issue.record("a failed host must reject further chunks until restarted")
        } catch {}
        await supervisor.stop()
    }

    @Test(arguments: [
        ("100.97.172.27", "http://100.97.172.27:8178"),
        (" mini ", "http://mini:8178"),
        ("mini:9000", "http://mini:9000"),
        ("http://mini:9000/inference?x=1", "http://mini:9000"),
        ("https://mini", "https://mini:8178"),
        ("", nil),
        ("ftp://mini", nil),
        ("http://", nil),
        ("mac-mini.tail1234.ts.net", "http://mac-mini.tail1234.ts.net:8178"),
        ("100.127.0.1", "http://100.127.0.1:8178"),
        ("localhost:8178", "http://localhost:8178"),
        // Plain HTTP off the tunnel would send audio in cleartext.
        ("192.168.188.88", nil),
        ("100.128.0.1", nil),
        ("whisper.example.com", nil),
        ("https://whisper.example.com", "https://whisper.example.com:8178")
    ] as [(String, String?)])
    func resolvesServerURLFromHost(host: String, expected: String?) {
        #expect(WhisperServerSupervisor.serverURL(forHost: host)?.absoluteString == expected)
    }

    @Test
    func integratesWithConfiguredWhisperServer() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let host = environment["WHISPER_SERVER_URL"],
              let serverURL = WhisperServerSupervisor.serverURL(forHost: host),
              let wavPath = environment["WHISPER_TEST_WAV"] else {
            return
        }
        let requestedLanguage = environment["WHISPER_TEST_LANGUAGE"] ?? "auto"

        let supervisor = try WhisperServerSupervisor(
            configuration: .init(serverURL: serverURL, requestedLanguage: requestedLanguage)
        )
        try await supervisor.start()
        let inference = try await supervisor.transcribe(
            .init(
                source: .microphone,
                sequence: 0,
                startMilliseconds: 0,
                endMilliseconds: 30_000,
                url: URL(fileURLWithPath: wavPath)
            )
        )
        #expect(inference.source == .microphone)
        #expect(!inference.language.isEmpty)
        #expect(!inference.text.isEmpty)
        if let expectedText = environment["WHISPER_EXPECTED_TEXT"] {
            #expect(inference.text.localizedCaseInsensitiveContains(expectedText))
        }
        if let expectedLanguage = environment["WHISPER_EXPECTED_LANGUAGE"] {
            #expect(inference.language.caseInsensitiveCompare(expectedLanguage) == .orderedSame)
        }
        #expect(!inference.segments.isEmpty)
        await supervisor.stop()
        #expect((await supervisor.snapshot()).state == .stopped)
    }

    private func isFailed(_ state: WhisperServerSupervisor.State) -> Bool {
        if case .failed = state { return true }
        return false
    }
}

private final class SupervisorStateCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [WhisperServerSupervisor.State] = []

    func record(_ state: WhisperServerSupervisor.State) {
        lock.lock()
        states.append(state)
        lock.unlock()
    }

    func contains(_ state: WhisperServerSupervisor.State) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return states.contains(state)
    }
}

/// A fake whisper-server on a free loopback port, standing in for the transcription host.
struct FakeWhisperFixture {
    let root: URL
    let serverURL: URL
    private let process: Process

    init(neverReady: Bool = false) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FakeWhisperServer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let scriptURL = root.appendingPathComponent("fake-whisper-server.py")
        try Data(Self.serverScript.utf8).write(to: scriptURL)

        let pipe = Pipe()
        process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [scriptURL.path, root.path, neverReady ? "never-ready" : "ready"]
        process.standardOutput = pipe
        try process.run()

        // The script prints its port once the socket is bound.
        var output = Data()
        while !output.contains(0x0A) {
            let data = pipe.fileHandleForReading.availableData
            guard !data.isEmpty else { break }
            output.append(data)
        }
        let line = String(decoding: output, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = Int(line),
              let url = URL(string: "http://127.0.0.1:\(port)") else {
            process.terminate()
            throw CocoaError(.fileReadCorruptFile)
        }
        serverURL = url
    }

    func configuration(
        startupTimeout: TimeInterval = 2,
        requestedLanguage: String = "auto"
    ) -> WhisperServerSupervisor.Configuration {
        .init(
            serverURL: serverURL,
            requestedLanguage: requestedLanguage,
            startupTimeout: startupTimeout,
            requestTimeout: 2
        )
    }

    func settings(requestedLanguage: String = "auto") -> TranscriptionRuntime.Settings {
        .init(serverURL: serverURL, requestedLanguage: requestedLanguage)
    }

    func request(
        named name: String,
        source: TranscriptionSource,
        sequence: Int
    ) -> TranscriptionChunkPipeline.Chunk {
        let url = root.appendingPathComponent(name)
        try? Data("RIFF-fake".utf8).write(to: url)
        return .init(
            source: source,
            sequence: sequence,
            startMilliseconds: Int64(sequence * 4_000),
            endMilliseconds: Int64(sequence * 4_000 + 5_000),
            url: url
        )
    }

    /// The `language` field of every /inference request the fake server has received.
    var requestedLanguages: [String] {
        let log = try? String(
            contentsOf: root.appendingPathComponent("requests.log"),
            encoding: .utf8
        )
        return log?.split(separator: "\n").map(String.init) ?? []
    }

    var inferenceRequestCount: Int {
        requestedLanguages.count
    }

    func isServerRunning() -> Bool {
        process.isRunning
    }

    /// The next `count` /inference requests answer 503.
    func failNextRequests(_ count: Int) throws {
        try Data(String(count).utf8).write(to: root.appendingPathComponent("fail-count"))
    }

    /// Every /inference request answers 422 until the file is removed.
    func rejectAllRequests() throws {
        try Data().write(to: root.appendingPathComponent("reject-all"))
    }

    var failedRequestCount: Int {
        let log = try? String(contentsOf: root.appendingPathComponent("failures.log"), encoding: .utf8)
        return log?.split(separator: "\n").count ?? 0
    }

    func remove() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: root)
    }

    private static let serverScript = """
    import http.server
    import json
    import os
    import re
    import sys
    import threading
    import time

    root = sys.argv[1]
    ready = sys.argv[2] == "ready"
    active = 0
    active_lock = threading.Lock()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format, *args):
            pass

        def send_json(self, status, payload):
            body = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path == "/health" and ready:
                self.send_json(200, {"status": "ok"})
            else:
                self.send_json(503, {"status": "loading model"})

        def do_POST(self):
            global active
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length)
            failures = os.path.join(root, "fail-count")
            if os.path.exists(failures):
                remaining = int(open(failures).read() or "0")
                if remaining > 0:
                    with open(failures, "w") as handle:
                        handle.write(str(remaining - 1))
                    with open(os.path.join(root, "failures.log"), "a") as log:
                        log.write("503\\n")
                    self.send_json(503, {"error": "temporarily unavailable"})
                    return
            if os.path.exists(os.path.join(root, "reject-all")):
                with open(os.path.join(root, "failures.log"), "a") as log:
                    log.write("422\\n")
                self.send_json(422, {"error": "rejected"})
                return
            if b'name="translate"\\r\\n\\r\\nfalse\\r\\n' not in body:
                self.send_json(422, {"error": "translate=false is required"})
                return
            language = re.search(rb'name="language"\\r\\n\\r\\n([^\\r]*)\\r\\n', body)
            if not language:
                self.send_json(422, {"error": "language is required"})
                return
            with open(os.path.join(root, "requests.log"), "a") as log:
                log.write(language.group(1).decode("utf-8") + "\\n")
            if b'filename="crash.wav"' in body:
                os._exit(7)
            if b'filename="translated.wav"' in body:
                self.send_json(200, {
                    "task": "translate",
                    "language": "italian",
                    "duration": 1.0,
                    "text": "translated text",
                    "segments": []
                })
                return
            if b'filename="silent.wav"' in body:
                self.send_json(200, {
                    "task": "transcribe",
                    "language": "english",
                    "duration": 1.0,
                    "text": "",
                    "segments": []
                })
                return
            with active_lock:
                active += 1
                observed_active = active
            time.sleep(0.15)
            with active_lock:
                active -= 1
            self.send_json(200, {
                "task": "transcribe",
                "language": "italian",
                "duration": 1.0,
                "text": "active=" + str(observed_active),
                "segments": [{"start": 0.0, "end": 1.0, "text": " prova"}]
            })

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    print(server.server_address[1], flush=True)
    server.serve_forever()
    """
}
