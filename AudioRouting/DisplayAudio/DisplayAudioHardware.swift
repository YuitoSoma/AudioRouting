import CoreAudio
import Foundation
import IOKit
import os

/// What a display's audio engine is doing, read from its driver.
struct DisplayEngineSample: Equatable, Sendable {
    /// Some app has the output open. Also true while the engine is stuck.
    let isRunning: Bool
    /// Goes up once per pass through the hardware buffer (about 4 times a second). It is the only
    /// reliable sign of life: callbacks keep coming on an estimated clock when the engine is stuck.
    let transferCount: Int
}

@MainActor
protocol DisplayAudioHardware: AnyObject {
    /// Nil for outputs that are not driven by the display driver.
    func sample(deviceUID: String) -> DisplayEngineSample?
    /// Makes the driver set up the display's audio link again, without touching the picture.
    func restartLink(of device: AudioOutputDevice, completion: @escaping @MainActor (Bool) -> Void)
    /// Devices came or went: which driver belongs to which display may have changed.
    func devicesChanged()
    /// Blocks until the restarts asked for so far are done, or for `timeout`.
    func waitForRestarts(timeout: TimeInterval)
}

/// The real hardware: Apple Silicon's display driver (DCPAVAudioDriver) and Core Audio.
@MainActor
final class DCPDisplayAudioHardware: DisplayAudioHardware {
    private nonisolated static let queue = DispatchQueue(label: "local.audiorouting.display-link")
    private nonisolated static let logger = Logger(subsystem: "local.audiorouting", category: "DisplayAudio")

    /// The driver of each display, found once: searching the registry costs far more than reading.
    private var services: [String: io_service_t] = [:]

    func devicesChanged() {
        services.values.forEach { IOObjectRelease($0) }
        services = [:]
    }

    func sample(deviceUID: String) -> DisplayEngineSample? {
        if let service = services[deviceUID] {
            if let sample = Self.read(service) { return sample }
            IOObjectRelease(service)
            services[deviceUID] = nil
        }
        guard let service = Self.findDriver(of: deviceUID) else { return nil }
        guard let sample = Self.read(service) else {
            IOObjectRelease(service)
            return nil
        }
        services[deviceUID] = service
        return sample
    }

    private static func property(_ service: io_service_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func read(_ service: io_service_t) -> DisplayEngineSample? {
        guard let running = property(service, "is running") as? Bool, let count = property(service, "TransferCount") as? Int else { return nil }
        return DisplayEngineSample(isRunning: running, transferCount: count)
    }

    /// The caller releases the result.
    private static func findDriver(of deviceUID: String) -> io_service_t? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVAudioDriver"), &iterator) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            if property(service, "device UID") as? String == deviceUID { return service }
            IOObjectRelease(service)
        }
        return nil
    }

    /// Changing the stream's physical format and back makes the driver stop and start only the
    /// audio link. Off the main thread: Core Audio answers slowly while an engine is stuck.
    func restartLink(of device: AudioOutputDevice, completion: @escaping @MainActor (Bool) -> Void) {
        let id = device.objectID
        Self.queue.async {
            let ok = Self.toggleFormat(id)
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(ok) } }
        }
    }

    func waitForRestarts(timeout: TimeInterval) {
        let done = DispatchSemaphore(value: 0)
        Self.queue.async { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    private nonisolated static func toggleFormat(_ device: AudioObjectID) -> Bool {
        do {
            let streams: [AudioStreamID] = try CoreAudioProperty.array(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            guard let stream = streams.first else { return false }
            let original = try CoreAudioProperty.value(stream, kAudioStreamPropertyPhysicalFormat, initial: AudioStreamBasicDescription())
            let available: [AudioStreamRangedDescription] = try CoreAudioProperty.array(stream, kAudioStreamPropertyAvailablePhysicalFormats)
            guard let other = otherFormat(than: original, in: available.map(\.mFormat)) else {
                logger.error("display link: no other format to switch to")
                return false
            }
            let changed = set(other, on: stream)
            let restored = set(original, on: stream) || set(original, on: stream)
            logger.notice("display link restart: changed \(changed, privacy: .public), restored \(restored, privacy: .public)")
            return changed && restored
        } catch {
            logger.error("display link restart: \(error, privacy: .public)")
            return false
        }
    }

    /// Another bit depth at the same sample rate, so apps see no sample rate change.
    nonisolated static func otherFormat(than current: AudioStreamBasicDescription, in formats: [AudioStreamBasicDescription]) -> AudioStreamBasicDescription? {
        formats.filter {
            $0.mFormatID == current.mFormatID && $0.mSampleRate == current.mSampleRate
                && $0.mChannelsPerFrame == current.mChannelsPerFrame && $0.mBitsPerChannel != current.mBitsPerChannel
        }.min { $0.mBitsPerChannel < $1.mBitsPerChannel }
    }

    private nonisolated static func set(_ format: AudioStreamBasicDescription, on stream: AudioStreamID) -> Bool {
        var format = format
        var address = CoreAudioProperty.address(kAudioStreamPropertyPhysicalFormat)
        let size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectSetPropertyData(stream, &address, 0, nil, size, &format)
        guard status == noErr else {
            logger.error("set physical format: \(CoreAudioError.statusCode(status), privacy: .public)")
            return false
        }
        // The change is applied asynchronously.
        for _ in 0..<60 {
            if let now = try? CoreAudioProperty.value(stream, kAudioStreamPropertyPhysicalFormat, initial: AudioStreamBasicDescription()),
               now.mBitsPerChannel == format.mBitsPerChannel, now.mSampleRate == format.mSampleRate { return true }
            usleep(50_000)
        }
        return false
    }
}
