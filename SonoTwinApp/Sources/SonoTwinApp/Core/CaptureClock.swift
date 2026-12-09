import CoreMedia
import Foundation

/// Places captured audio on the uptime clock the recording timeline uses.
enum CaptureClock {
    /// Largest plausible delay between a sample's capture and its callback; a larger or
    /// negative one means the timestamp is on another clock and is not used.
    private static let maxDelaySeconds = 2.0
    private static let toleranceSeconds = 0.05

    /// Uptime, in nanoseconds, of the first sample in `sampleBuffer`, from its presentation
    /// timestamp on the host clock; nil when the buffer carries no usable timestamp.
    static func firstSampleUptimeNanoseconds(of sampleBuffer: CMSampleBuffer) -> UInt64? {
        let presentation = sampleBuffer.presentationTimeStamp
        guard presentation.isValid, presentation.isNumeric else { return nil }
        let delay = CMTimeGetSeconds(
            CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), presentation)
        )
        guard delay.isFinite, delay >= -toleranceSeconds, delay <= maxDelaySeconds else {
            return nil
        }
        let now = DispatchTime.now().uptimeNanoseconds
        let delayNanoseconds = UInt64(max(0, delay) * 1_000_000_000)
        return now > delayNanoseconds ? now - delayNanoseconds : 0
    }
}
