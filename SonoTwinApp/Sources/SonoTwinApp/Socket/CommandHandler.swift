import Foundation

/// Processes newline-delimited JSON commands received over the Unix socket.
struct CommandHandler {
    enum Action: String, Codable {
        case start
        case stop
        case status
        case checkTranscription
        case cancelTranscription
        case doctor
    }

    struct Command: Codable {
        let action: Action
        let output: String?
        let duration: Int?
        let systemAudio: Bool?
        let microphone: Bool?
        let transcription: Bool?
        let transcriptionHost: String?
        let language: String?
    }

    struct TranscriptionStatus: Codable, Equatable {
        let enabled: Bool
        let state: TranscriptionRuntime.State
        let serverState: String
        let serverHealthy: Bool
        let host: String
        let bundlePath: String?
        let transcriptPath: String?
        let jsonlPath: String?
        let lastCompletedSequence: Int?
        let backlog: Int
        let lagMilliseconds: Int64
        let error: String?
        /// Chunks the host kept rejecting, left out of the transcript (see `session.json`).
        let skippedChunks: Int
    }

    struct Permissions: Codable, Equatable {
        let microphone: PermissionManager.PermissionState
        let screenRecording: PermissionManager.PermissionState
    }

    struct Response: Codable, Equatable {
        let success: Bool
        let recording: Bool
        let elapsedSeconds: Int?
        let outputPath: String?
        /// Microphone captured by the current recording, or the one the next recording will use.
        let microphoneDevice: String?
        let error: String?
        /// Sources of the current recording that stopped delivering audio, if any.
        let stalledSources: [String]?
        /// Why the current or last recording stopped writing its WAV, if it did.
        let recordingError: String?
        /// Why the last recording stopped (`requested`, `duration`, `writeError`, `quit`) and
        /// when (ISO 8601); absent while recording or before the first stop.
        let stoppedReason: String?
        let stoppedAt: String?
        /// Privacy grants: `authorized`, `denied`, `notDetermined` or `unknown`.
        let permissions: Permissions
        let transcription: TranscriptionStatus
    }

    private let recordingState: RecordingState

    init(recordingState: RecordingState) {
        self.recordingState = recordingState
    }

    @MainActor
    func handle(_ data: Data) async -> Data {
        guard let command = try? JSONDecoder().decode(Command.self, from: data) else {
            return encodeResponse(
                makeResponse(
                    success: false,
                    elapsedSeconds: nil,
                    outputPath: nil,
                    error: "Invalid JSON command"
                )
            )
        }

        switch command.action {
        case .start:
            return await handleStart(command)
        case .stop:
            return await handleStop()
        case .status:
            // Re-read the grants so a change made in System Settings shows at once.
            await recordingState.permissionManager.refreshPermissions()
            return encodeResponse(makeResponse(success: true))
        case .checkTranscription:
            if let host = command.transcriptionHost,
               !recordingState.isRecording,
               !recordingState.canCancelTranscription {
                recordingState.transcriptionHost = host
            }
            await recordingState.checkTranscriptionServer()
            let healthy = recordingState.transcriptionSnapshot.serverHealthy
            return encodeResponse(
                makeResponse(
                    success: healthy,
                    error: healthy ? nil : recordingState.transcriptionError
                )
            )
        case .cancelTranscription:
            await recordingState.cancelTranscription()
            return encodeResponse(makeResponse(success: true))
        case .doctor:
            let diagnosis = await SetupModel.diagnose(state: recordingState)
            return encode(DoctorResponse(success: diagnosis.isComplete, setup: diagnosis))
        }
    }

    @MainActor
    private func handleStart(_ command: Command) async -> Data {
        guard !recordingState.isRecording else {
            return encodeResponse(
                makeResponse(
                    success: false,
                    elapsedSeconds: Int(recordingState.elapsedTime),
                    error: "Already recording"
                )
            )
        }
        // Refuse before touching settings: a start still in progress reads them.
        guard !recordingState.isStarting, !recordingState.isStopping else {
            return encodeResponse(
                makeResponse(
                    success: false,
                    error: RecordingEngine.EngineError.alreadyStarted.localizedDescription
                )
            )
        }

        if let systemAudio = command.systemAudio {
            recordingState.recordSystemAudio = systemAudio
        }
        if let microphone = command.microphone {
            recordingState.recordMicrophone = microphone
        }
        // A duration applies to this recording only; omitting it records until stopped.
        recordingState.duration = command.duration.map(TimeInterval.init)
        if let transcription = command.transcription {
            recordingState.transcriptionEnabled = transcription
        }
        if let host = command.transcriptionHost {
            recordingState.transcriptionHost = host
        }
        if let language = command.language {
            recordingState.transcriptionLanguage = language
        }

        let outputPath: URL?
        if let output = command.output {
            if output.hasPrefix("/") {
                outputPath = URL(fileURLWithPath: output)
            } else {
                outputPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                    .appendingPathComponent(output)
            }
        } else {
            outputPath = nil
        }

        do {
            try await recordingState.startRecording(outputPath: outputPath)
            return encodeResponse(
                makeResponse(
                    success: true,
                    elapsedSeconds: 0,
                    outputPath: recordingState.outputPath?.path
                )
            )
        } catch {
            return encodeResponse(
                makeResponse(
                    success: false,
                    elapsedSeconds: nil,
                    outputPath: nil,
                    error: error.localizedDescription
                )
            )
        }
    }

    @MainActor
    private func handleStop() async -> Data {
        guard recordingState.isRecording else {
            return encodeResponse(
                makeResponse(
                    success: false,
                    elapsedSeconds: nil,
                    outputPath: nil,
                    error: "Not recording"
                )
            )
        }

        let elapsed = Int(recordingState.elapsedTime)
        let path = recordingState.outputPath?.path
        await recordingState.stopRecording()
        return encodeResponse(
            makeResponse(
                success: true,
                elapsedSeconds: elapsed,
                outputPath: path
            )
        )
    }

    @MainActor
    private func makeResponse(
        success: Bool,
        elapsedSeconds: Int? = nil,
        outputPath: String? = nil,
        error: String? = nil
    ) -> Response {
        let snapshot = recordingState.transcriptionSnapshot
        return Response(
            success: success,
            recording: recordingState.isRecording,
            elapsedSeconds: elapsedSeconds
                ?? (recordingState.isRecording ? Int(recordingState.elapsedTime) : nil),
            outputPath: outputPath ?? recordingState.outputPath?.path,
            microphoneDevice: recordingState.recordMicrophone
                ? recordingState.activeMicrophoneName ?? recordingState.plannedMicrophoneName
                : nil,
            error: error,
            stalledSources: recordingState.stalledSources.isEmpty
                ? nil
                : recordingState.stalledSources.map(\.rawValue).sorted(),
            recordingError: recordingState.recordingError,
            stoppedReason: recordingState.isRecording ? nil : recordingState.lastStop?.reason.rawValue,
            stoppedAt: recordingState.isRecording
                ? nil
                : recordingState.lastStop.map { ISO8601DateFormatter().string(from: $0.at) },
            permissions: Permissions(
                microphone: recordingState.permissionManager.microphonePermission,
                screenRecording: recordingState.permissionManager.screenRecordingPermission
            ),
            transcription: TranscriptionStatus(
                enabled: recordingState.transcriptionEnabled,
                state: recordingState.transcriptionDisplayState,
                serverState: Self.serverStateDescription(snapshot.serverState),
                serverHealthy: snapshot.serverHealthy,
                host: recordingState.transcriptionHost,
                bundlePath: snapshot.bundleURL?.path,
                transcriptPath: snapshot.transcriptURL?.path,
                jsonlPath: snapshot.jsonlURL?.path,
                lastCompletedSequence: snapshot.lastCompletedSequence,
                backlog: snapshot.backlog,
                lagMilliseconds: snapshot.lagMilliseconds,
                error: recordingState.transcriptionError,
                skippedChunks: snapshot.skippedChunks
            )
        )
    }

    private func encodeResponse(_ response: Response) -> Data {
        encode(response)
    }

    private func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)) ?? Data()
    }

    /// `doctor`: the guided setup's checks; `success` is true when all pass.
    struct DoctorResponse: Codable, Equatable {
        let success: Bool
        let setup: SetupDiagnosis
    }

    private static func serverStateDescription(
        _ state: WhisperServerClient.State
    ) -> String {
        switch state {
        case .idle: return "idle"
        case .starting: return "starting"
        case .ready: return "ready"
        case .stopping: return "stopping"
        case .stopped: return "stopped"
        case .failed: return "failed"
        }
    }
}
