import AVFoundation
import CoreMedia

// MARK: - MicrophoneCapture
// Captures audio from the microphone using AVCaptureSession.
//
// Why AVCaptureSession instead of AVAudioEngine?
// AVAudioEngine's installTap() doesn't work when the app is launched via `open`
// (which is required for microphone permission prompts). AVCaptureSession works
// in both direct and `open` launch scenarios.
//
// This class also resamples audio to a consistent sample rate (48kHz).
// Different microphones use different rates (e.g., AirPods use 24kHz).
//
// @unchecked Sendable: Audio callbacks come from AVCaptureSession's threads.
// NSObject: Required for AVCaptureAudioDataOutputSampleBufferDelegate.

final class MicrophoneCapture: NSObject, @unchecked Sendable, AVCaptureAudioDataOutputSampleBufferDelegate {

    // MARK: - Properties

    /// The capture session manages input/output connections.
    private var captureSession: AVCaptureSession?

    /// Whether we're currently capturing.
    private var isRunning = false

    /// Callback for delivering audio samples, with the uptime (nanoseconds) of the first
    /// sample when the buffer's timestamp gives it.
    var onSamples: ((AVAudioPCMBuffer, UInt64?) -> Void)?

    /// Target output format (consistent sample rate and channels).
    private let outputFormat: AVAudioFormat
    private let sampleRate: Double
    private let channels: UInt32

    /// Audio converter for resampling.
    /// Created lazily when we know the input format.
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?

    /// Requested input device (`AVCaptureDevice.uniqueID`); nil means system default.
    private let deviceID: String?

    // MARK: - Initialization

    init(deviceID: String? = nil, sampleRate: Double = 48000, channels: UInt32 = 2) {
        self.deviceID = deviceID
        self.sampleRate = sampleRate
        self.channels = channels
        // standardFormatWithSampleRate creates a standard float32 non-interleaved format.
        self.outputFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
        super.init()
    }

    // MARK: - Device Discovery

    struct Device: Hashable, Identifiable, Sendable {
        let id: String  // AVCaptureDevice.uniqueID, stable across reconnections
        let name: String
    }

    /// Audio input devices currently connected (built-in, USB, Bluetooth).
    static func availableDevices() -> [Device] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        ).devices.map { Device(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// The device macOS reports as default input. Calls may switch the system
    /// input only transiently, so this is not necessarily the headset in use.
    static func systemDefaultDevice() -> Device? {
        AVCaptureDevice.default(for: .audio).map { Device(id: $0.uniqueID, name: $0.localizedName) }
    }

    // MARK: - Permission Handling

    /// Check current microphone permission status.
    func hasPermission() -> Bool {
        return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// Get the detailed permission status.
    func permissionStatus() -> AVAuthorizationStatus {
        return AVCaptureDevice.authorizationStatus(for: .audio)
    }

    /// Request microphone permission.
    /// Returns true if granted.
    func requestPermission() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)

        switch status {
        case .authorized:
            return true
        case .notDetermined:
            // This triggers the permission dialog and waits for user response.
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    // MARK: - Capture Control

    /// Start capturing from the requested microphone, or the system default when
    /// none was requested or the requested device is not connected.
    /// Returns the name of the device actually captured.
    /// 'throws' because device access can fail.
    @discardableResult
    func start() throws -> String {
        // MARK: Create Capture Session
        let session = AVCaptureSession()
        session.beginConfiguration()  // Batch configuration changes

        // MARK: Add Audio Input
        let requestedDevice = deviceID.flatMap { AVCaptureDevice(uniqueID: $0) }
        guard let audioDevice = requestedDevice ?? AVCaptureDevice.default(for: .audio) else {
            throw NSError(domain: "MicrophoneCapture", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No audio device available"])
        }

        // Create an input from the device.
        let audioInput = try AVCaptureDeviceInput(device: audioDevice)

        // Check if we can add it to the session.
        guard session.canAddInput(audioInput) else {
            throw NSError(domain: "MicrophoneCapture", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Cannot add audio input"])
        }
        session.addInput(audioInput)

        // MARK: Add Audio Output
        let audioOutput = AVCaptureAudioDataOutput()

        // Create a dedicated queue for audio processing.
        // .userInteractive QoS for low-latency audio handling.
        let queue = DispatchQueue(label: "com.sonotwin.mic", qos: .userInteractive)

        // Set ourselves as the delegate to receive audio samples.
        audioOutput.setSampleBufferDelegate(self, queue: queue)

        guard session.canAddOutput(audioOutput) else {
            throw NSError(domain: "MicrophoneCapture", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Cannot add audio output"])
        }
        session.addOutput(audioOutput)

        // Apply the configuration.
        session.commitConfiguration()

        // Start the capture session.
        session.startRunning()

        captureSession = session
        isRunning = true
        return audioDevice.localizedName
    }

    /// Stop capturing.
    func stop() {
        if isRunning, let session = captureSession {
            session.stopRunning()
            captureSession = nil
            isRunning = false
        }
    }

    // MARK: - AVCaptureAudioDataOutputSampleBufferDelegate

    /// Called by AVCaptureSession when audio samples are available.
    /// This runs on our dedicated queue.
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {

        // MARK: Input Format
        // Use the format the device actually delivers (sample type, channel count, interleaving)
        // and rebuild the converter when it changes mid-session, e.g. on a Bluetooth profile
        // switch.
        guard let formatDesc = sampleBuffer.formatDescription else { return }
        let sourceFormat = AVAudioFormat(cmAudioFormatDescription: formatDesc)
        if converter == nil || inputFormat != sourceFormat {
            inputFormat = sourceFormat
            converter = AVAudioConverter(from: sourceFormat, to: outputFormat)
        }

        guard let converter = converter, let inputFormat = inputFormat else { return }

        // MARK: Copy Input
        let inputFrameCount = AVAudioFrameCount(sampleBuffer.numSamples)
        guard inputFrameCount > 0,
              let inputBuffer = AVAudioPCMBuffer(
                pcmFormat: inputFormat,
                frameCapacity: inputFrameCount
              ) else { return }
        inputBuffer.frameLength = inputFrameCount

        // CoreMedia copies into the buffer's own layout, bounded by its capacity.
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(inputFrameCount),
            into: inputBuffer.mutableAudioBufferList
        ) == noErr else { return }

        // MARK: Resample
        // Calculate output frame count based on sample rate ratio.
        // If input is 24kHz and output is 48kHz, we get 2x as many output frames.
        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let outputFrameCount = AVAudioFrameCount(Double(inputFrameCount) * ratio)

        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputFrameCount) else { return }

        // AVAudioConverter.convert() does the actual resampling.
        var error: NSError?
        var inputConsumed = false

        let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            // This closure is called to provide input to the converter.
            if inputConsumed {
                outStatus.pointee = .noDataNow  // No more input
                return nil
            }
            inputConsumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard status != .error, error == nil else { return }

        // MARK: Deliver to Callback
        onSamples?(outputBuffer, CaptureClock.firstSampleUptimeNanoseconds(of: sampleBuffer))
    }
}
