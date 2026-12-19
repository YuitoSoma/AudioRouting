import CoreAudio
import Foundation
import os

struct CoreAudioError: Error, CustomStringConvertible {
    let status: OSStatus
    let operation: String

    /// For logs: "AudioDeviceStart failed (OSStatus 560947818 '!hog')".
    var description: String { "\(operation) failed (\(Self.statusCode(status)))" }

    /// For the menu: a short Japanese explanation, with the code for anything unrecognised.
    var userMessage: String {
        if let explanation = Self.explanation(status) {
            return "\(explanation)（\(Self.statusCode(status))）"
        }
        return "Core Audio のエラー（\(operation): \(Self.statusCode(status))）"
    }

    /// "OSStatus 560947818 '!hog'", or just the number when it is not a four-character code.
    static func statusCode(_ status: OSStatus) -> String {
        let code = CoreAudioProperty.fourCC(UInt32(bitPattern: status))
        return code == String(UInt32(bitPattern: status)) ? "OSStatus \(status)" : "OSStatus \(status) '\(code)'"
    }

    static func explanation(_ status: OSStatus) -> String? {
        switch status {
        case kAudioHardwareNotRunningError: "Core Audio が動いていません"
        case kAudioHardwareUnspecifiedError: "Core Audio で原因不明のエラーが起きました"
        case kAudioHardwareUnknownPropertyError: "このデバイスが対応していない操作です"
        case kAudioHardwareBadPropertySizeError: "Core Audio に渡したデータの大きさが不正です"
        case kAudioHardwareIllegalOperationError: "いまは実行できない操作です"
        case kAudioHardwareBadObjectError, kAudioHardwareBadDeviceError: "デバイスが見つかりません（外れた可能性があります）"
        case kAudioHardwareBadStreamError: "デバイスのストリームが見つかりません"
        case kAudioHardwareUnsupportedOperationError: "このデバイスでは使えない操作です"
        case kAudioDeviceUnsupportedFormatError: "デバイスが対応していない形式です"
        case kAudioDevicePermissionsError: "他のアプリがデバイスを独占しています"
        case kAudioHardwareNotReadyError: "デバイスの準備ができていません"
        default: nil
        }
    }
}

/// Thin typed wrappers over AudioObjectGetPropertyData and friends.
enum CoreAudioProperty {
    static let systemObject = AudioObjectID(kAudioObjectSystemObject)

    static func address(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    static func value<T: BitwiseCopyable>(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        initial: T
    ) throws -> T {
        var addr = address(selector, scope: scope)
        var size = UInt32(MemoryLayout<T>.size)
        var value = initial
        let status = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value)
        guard status == noErr else { throw CoreAudioError(status: status, operation: "get \(fourCC(selector))") }
        return value
    }

    static func array<T>(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> [T] {
        var addr = address(selector, scope: scope)
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size)
        guard status == noErr else { throw CoreAudioError(status: status, operation: "size \(fourCC(selector))") }
        let capacity = Int(size) / MemoryLayout<T>.stride
        guard capacity > 0 else { return [] }
        let result = [T](unsafeUninitializedCapacity: capacity) { buffer, initialized in
            var readSize = size
            status = AudioObjectGetPropertyData(object, &addr, 0, nil, &readSize, buffer.baseAddress!)
            initialized = status == noErr ? Int(readSize) / MemoryLayout<T>.stride : 0
        }
        guard status == noErr else { throw CoreAudioError(status: status, operation: "get \(fourCC(selector))") }
        return result
    }

    static func string(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) throws -> String {
        var addr = address(selector, scope: scope)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var ref: Unmanaged<CFString>?
        let status = AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ref)
        guard status == noErr else { throw CoreAudioError(status: status, operation: "get \(fourCC(selector))") }
        return ref?.takeRetainedValue() as String? ?? ""
    }

    private static let logger = Logger(subsystem: "local.audiorouting", category: "CoreAudioProperty")

    /// The object with this UID (a tap or a device), or nil if the HAL does not know it (yet).
    static func object(uid: String, _ translation: AudioObjectPropertySelector) -> AudioObjectID? {
        var addr = address(translation)
        var uid = uid as CFString
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &uid) { qualifier in
            AudioObjectGetPropertyData(systemObject, &addr, UInt32(MemoryLayout<CFString>.size), qualifier, &size, &object)
        }
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    /// Listener blocks must not run on the main queue: when an object dies during a HAL call made on
    /// the main thread, the HAL calls its listeners with dispatch_sync, which traps if their queue is
    /// the one it is on. They run here and hop to the main queue.
    private static let listenerQueue = DispatchQueue(label: "local.audiorouting.listeners", qos: .userInitiated)

    /// Registers a listener whose `handler` runs on the main queue, never after the observation
    /// was invalidated. Returns nil (and logs why) if Core Audio refuses it.
    static func listen(
        _ object: AudioObjectID,
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        handler: @escaping @MainActor () -> Void
    ) -> AudioObservation? {
        var addr = address(selector, scope: scope)
        let isActive = OSAllocatedUnfairLock(initialState: true)
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            DispatchQueue.main.async {
                guard isActive.withLock({ $0 }) else { return }
                MainActor.assumeIsolated { handler() }
            }
        }
        let status = AudioObjectAddPropertyListenerBlock(object, &addr, listenerQueue, block)
        guard status == noErr else {
            logger.error("listen \(fourCC(selector), privacy: .public) on object \(object, privacy: .public): \(CoreAudioError.statusCode(status), privacy: .public)")
            return nil
        }
        return AudioObservation {
            isActive.withLock { $0 = false }
            var addr = addr
            AudioObjectRemovePropertyListenerBlock(object, &addr, listenerQueue, block)
        }
    }

    static func fourCC(_ value: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((value >> $0) & 0xFF) }
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
            return String(decoding: bytes, as: UTF8.self)
        }
        return String(value)
    }
}
