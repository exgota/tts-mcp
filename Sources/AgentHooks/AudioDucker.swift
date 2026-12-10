import CoreAudio
import Darwin
import Foundation

/// Turns the other processes on an output device down for one line and gives their level back.
///
/// It uses the private Core Audio call `AudioDeviceDuck`, which leaves the caller at full level and
/// asks for no permission. The call is looked up while running, so a macOS without it costs only
/// the ducking.
public final class AudioDucker: @unchecked Sendable {
    /// Sets the level of every other process on `device` over `rampSeconds`, where 1 is their own
    /// level, and returns an `OSStatus`.
    public typealias DuckCall = (_ device: UInt32, _ level: Float, _ rampSeconds: Float) -> Int32

    private let duck: DuckCall?
    private let lock = NSLock()
    private var duckedDevice: UInt32?
    private var closed = false

    public init(duck: DuckCall? = AudioDucker.systemCall()) {
        self.duck = duck
    }

    public var isAvailable: Bool { duck != nil }

    /// `AudioDeviceDuck`, or nil when this macOS does not have it.
    public static func systemCall(
        library: String = "/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox",
        symbol: String = "AudioDeviceDuck"
    ) -> DuckCall? {
        guard let handle = dlopen(library, RTLD_LAZY), let address = dlsym(handle, symbol) else { return nil }
        typealias Function = @convention(c) (AudioDeviceID, Float32, UnsafePointer<AudioTimeStamp>?, Float32) -> OSStatus
        let function = unsafeBitCast(address, to: Function.self)
        return { function($0, $1, nil, $2) }
    }

    /// False when the others could not be turned down. `restore` is due either way.
    @discardableResult
    public func duckOthers(on device: UInt32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let duck, !closed else { return false }
        // One device is held at a time, so none is left down.
        if let previous = duckedDevice, previous != device { _ = duck(previous, 1, AudioDucking.fadeUpSeconds) }
        duckedDevice = device
        return duck(device, AudioDucking.level, AudioDucking.fadeDownSeconds) == noErr
    }

    /// Gives the level back, and does nothing when none was taken. False when Core Audio refused,
    /// in which case the next call tries again.
    @discardableResult
    public func restore() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return giveBack(over: AudioDucking.fadeUpSeconds)
    }

    /// For a process about to end: gives the level back at once and turns nothing down any more.
    public func shutDown() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        _ = giveBack(over: 0)
    }

    /// Called with the lock held.
    private func giveBack(over seconds: Float) -> Bool {
        guard let duck, let device = duckedDevice else { return true }
        guard duck(device, 1, seconds) == noErr else { return false }
        duckedDevice = nil
        return true
    }
}
