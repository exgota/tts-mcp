import AgentHooks
import AudioToolbox
import CoreAudio
import Foundation
import SpeechEngine

/// Plays one alert on the current default output device and returns when it has ended.
///
/// The chime starts at once and the speech is synthesized while it plays, so a synthesis shorter
/// than the chime adds no delay. The two use separate audio queues, because a buffer added to a
/// queue that has already run dry loses its beginning.
///
/// Each queue is new, with no device selected, so it binds to whatever the default is at that moment
/// and follows later changes. Nothing holds the device open between alerts. If the device
/// disappears and playback stops or stalls, the alert starts again on the new default.
///
/// `stop` is asked every 10 ms while anything plays. When it answers true the sound fades out over
/// 30 ms, so it ends without a click, and the call throws `Interrupted`.
enum AudioOutput {
    struct Failure: Error, LocalizedError {
        let description: String
        var errorDescription: String? { description }
    }

    struct Interrupted: Error {}

    struct Playback {
        let attempts: Int
        /// When the first sound began, by the audio queue's clock.
        let began: Date
    }

    static let maximumAttempts = 3

    static func defaultDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
            device != 0 else { return nil }
        return device
    }

    static func defaultDeviceName() -> String? {
        guard let device = defaultDevice() else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr else { return nil }
        return name?.takeRetainedValue() as String?
    }

    /// Calls `speech` once, after the chime has started. Only device failures are retried; an
    /// error from `speech` ends the alert.
    ///
    /// This is the one way words are played, so ducking lives here: `deviceToDuck` is asked as the
    /// chime starts, and on the device it returns other apps stay turned down until the line has
    /// ended, however it ends.
    static func play(
        chime: [Float], volume: Float, ducker: AudioDucker, deviceToDuck: () -> AudioDeviceID?,
        log: (String) -> Void, stop: @escaping () -> Bool, speech: () throws -> [Float]
    ) throws -> Playback {
        var opening: Sound?
        do { opening = try Sound(chime, volume: volume) } catch { log("chime failed: \(error.localizedDescription)") }
        // Deferred before everything else here, so it runs last, after our own sound has ended.
        defer { if !ducker.restore() { log("AudioDeviceDuck failed; other audio may still be turned down") } }
        if let device = deviceToDuck(), !ducker.duckOthers(on: device) {
            log("AudioDeviceDuck failed; other audio was not turned down")
        }
        // Kept until the speech has played, so the device stays awake between the two.
        defer { withExtendedLifetime(opening) {} }
        // Watches the chime while synthesis runs: notes when the device started it, and is done when
        // the chime is over.
        var began: Date?
        let chiming = DispatchGroup()
        if let opening {
            DispatchQueue.global(qos: .userInteractive).async(group: chiming) {
                repeat {
                    began = began ?? opening.audibleSince()
                    if stop() {
                        opening.fadeOut()
                        return
                    }
                    Thread.sleep(forTimeInterval: 0.01)
                } while ProcessInfo.processInfo.systemUptime < opening.startedAt + opening.seconds
            }
        }
        defer { chiming.wait() }
        let words = try speech()
        chiming.wait()
        // Synthesis cannot be cut short, but its words need not be played.
        if stop() { throw Interrupted() }

        return try playRetrying(
            opening == nil ? chime + words : words, retry: chime + words, volume: volume, began: began, log: log,
            stop: stop)
    }

    /// A chime with no words after it, played to its end with the same retries as speech.
    static func playChime(
        _ chime: [Float], volume: Float, log: (String) -> Void, stop: @escaping () -> Bool
    ) throws -> Playback {
        try playRetrying(chime, retry: chime, volume: volume, began: nil, log: log, stop: stop)
    }

    /// Plays `first`; after a device failure, plays `retry` from the start.
    private static func playRetrying(
        _ first: [Float], retry: [Float], volume: Float, began: Date?, log: (String) -> Void,
        stop: () -> Bool
    ) throws -> Playback {
        var samples = first
        var attempt = 1
        while true {
            do {
                let heard = try playToEnd(samples, volume: volume, stop: stop)
                return Playback(attempts: attempt, began: began ?? heard)
            } catch let failure as Failure {
                log("playback attempt \(attempt) failed: \(failure.description)")
                guard attempt < maximumAttempts else { throw failure }
                Thread.sleep(forTimeInterval: 0.4 * Double(attempt))
                attempt += 1
                samples = retry
            }
        }
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw Failure(description: "\(operation) failed with status \(status)") }
    }

    /// An audio queue holding one whole sound, already started, that ends by itself.
    private final class Sound {
        let queue: AudioQueueRef
        let seconds: Double
        let startedAt: TimeInterval

        init(_ samples: [Float], volume: Float) throws {
            var format = AudioStreamBasicDescription(
                mSampleRate: Double(SpeechSynthesizer.sampleRate), mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
            var created: AudioQueueRef?
            // A nil run loop runs the callback on the queue's own thread.
            try check(AudioQueueNewOutput(&format, { _, _, _ in }, nil, nil, nil, 0, &created), "AudioQueueNewOutput")
            guard let queue = created else { throw Failure(description: "no audio queue") }
            self.queue = queue
            seconds = Double(samples.count) / Double(SpeechSynthesizer.sampleRate)
            startedAt = ProcessInfo.processInfo.systemUptime

            let byteCount = UInt32(samples.count * MemoryLayout<Float>.size)
            var allocated: AudioQueueBufferRef?
            try check(AudioQueueAllocateBuffer(queue, byteCount, &allocated), "AudioQueueAllocateBuffer")
            guard let buffer = allocated else { throw Failure(description: "no audio buffer") }
            samples.withUnsafeBytes { buffer.pointee.mAudioData.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            buffer.pointee.mAudioDataByteSize = byteCount
            try check(AudioQueueEnqueueBuffer(queue, buffer, 0, nil), "AudioQueueEnqueueBuffer")
            try check(AudioQueueSetParameter(queue, kAudioQueueParam_Volume, volume), "AudioQueueSetParameter")
            try check(AudioQueueStart(queue, nil), "AudioQueueStart")
            // Asynchronous stop: the queue ends by itself once the buffer has played.
            try check(AudioQueueStop(queue, false), "AudioQueueStop")
        }

        deinit { AudioQueueDispose(queue, true) }

        /// Ramps the gain to zero, then stops at once.
        func fadeOut() {
            AudioQueueSetParameter(queue, kAudioQueueParam_VolumeRampTime, 0.03)
            AudioQueueSetParameter(queue, kAudioQueueParam_Volume, 0)
            Thread.sleep(forTimeInterval: 0.035)
            AudioQueueStop(queue, true)
        }

        /// Samples played so far, while the queue has a running clock.
        func position() -> Double? {
            var timestamp = AudioTimeStamp()
            guard AudioQueueGetCurrentTime(queue, nil, &timestamp, nil) == noErr, timestamp.mSampleTime > 0
            else { return nil }
            return timestamp.mSampleTime
        }

        func audibleSince() -> Date? {
            position().map { Date(timeIntervalSinceNow: -$0 / Double(SpeechSynthesizer.sampleRate)) }
        }
    }

    /// Returns when the sound began.
    private static func playToEnd(_ samples: [Float], volume: Float, stop: () -> Bool) throws -> Date {
        let sound = try Sound(samples, volume: volume)
        var position = 0.0
        var audibleSince: Date?
        var lastProgress = sound.startedAt
        // Starting is asynchronous: until the queue has been seen running, "not running" only
        // means it has not begun. The stall limit below bounds that wait.
        var hasRun = false
        while true {
            Thread.sleep(forTimeInterval: 0.01)
            if stop() {
                sound.fadeOut()
                throw Interrupted()
            }
            audibleSince = audibleSince ?? sound.audibleSince()
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            try check(
                AudioQueueGetProperty(sound.queue, kAudioQueueProperty_IsRunning, &running, &size),
                "AudioQueueGetProperty")
            let now = ProcessInfo.processInfo.systemUptime
            let elapsed = now - sound.startedAt
            if running != 0 {
                hasRun = true
            } else if hasRun {
                guard elapsed >= sound.seconds - 0.3 else {
                    throw Failure(description: String(format: "stopped after %.2f of %.2f s", elapsed, sound.seconds))
                }
                return audibleSince ?? Date(timeIntervalSinceNow: -elapsed)
            }
            if let current = sound.position(), current > position {
                position = current
                lastProgress = now
            }
            // A cold Bluetooth device can take a moment to start; a healthy one never pauses this long.
            if now - lastProgress > 2.5 || elapsed > sound.seconds + 6 {
                throw Failure(description: String(
                    format: "stalled at %.2f of %.2f s", position / Double(SpeechSynthesizer.sampleRate), sound.seconds))
            }
        }
    }
}
