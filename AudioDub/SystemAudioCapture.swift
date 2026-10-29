import AVFoundation
import CoreAudio
import Foundation
import os

/// Captures every other app's output with a Core Audio process tap.
///
/// Tapped apps are silenced at the speakers. This process is excluded, so Audio Dub can play the
/// dubbed voice in front and a quieter copy of the original behind it.
final class SystemAudioCapture {
    private let logger = Logger(subsystem: "com.woojincho.AudioDub", category: "capture")
    private let ioQueue = DispatchQueue(label: "com.woojincho.AudioDub.capture")

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var inputFormat: AVAudioFormat?
    private var handler: ((AVAudioPCMBuffer) -> Void)?
    private var levelHandler: ((Float) -> Void)?
    private var lastLevelUpdate = Date.distantPast
    private var accepting = false

    var isRunning: Bool { accepting }

    func start(
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void,
        onLevel: @escaping (Float) -> Void
    ) throws {
        if accepting {
            stop()
        }

        let tapUUID = UUID()
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcessIDs())
        description.uuid = tapUUID
        description.name = "Audio Dub"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        if let bundleID = Bundle.main.bundleIdentifier {
            description.bundleIDs = [bundleID]
        }

        var createdTap = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(description, &createdTap)
        guard tapStatus == noErr, createdTap != AudioObjectID(kAudioObjectUnknown) else {
            throw CaptureError.failed("Couldn't start listening to system audio", status: tapStatus)
        }
        tapID = createdTap

        let tapUID = copyStringProperty(tapID, selector: kAudioTapPropertyUID) ?? tapUUID.uuidString
        let aggregateUID = UUID().uuidString
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Audio Dub",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: 1,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceTapAutoStartKey: 0,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: 1,
                ],
            ],
        ]

        var createdAggregate = AudioObjectID(kAudioObjectUnknown)
        let aggregateStatus = AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &createdAggregate)
        guard aggregateStatus == noErr, createdAggregate != AudioObjectID(kAudioObjectUnknown) else {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
            throw CaptureError.failed("Couldn't open the audio tap", status: aggregateStatus)
        }
        aggregateID = createdAggregate
        inputFormat = streamFormat(of: aggregateID, scope: kAudioDevicePropertyScopeInput) ?? streamFormat(of: tapID, scope: kAudioObjectPropertyScopeGlobal)

        guard let inputFormat else {
            teardownDevices()
            throw CaptureError.message("System audio didn't report a format Audio Dub can read.")
        }

        handler = onBuffer
        levelHandler = onLevel
        accepting = true

        var proc: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, ioQueue) { [weak self] _, inputData, _, _, _ in
            self?.handle(inputData)
        }
        guard procStatus == noErr, let proc else {
            accepting = false
            teardownDevices()
            throw CaptureError.failed("Couldn't read system audio", status: procStatus)
        }
        ioProcID = proc

        let startStatus = AudioDeviceStart(aggregateID, proc)
        guard startStatus == noErr else {
            stop()
            throw CaptureError.failed("Couldn't start system audio", status: startStatus)
        }

        logger.info("Listening. sampleRate=\(inputFormat.sampleRate, privacy: .public) channels=\(inputFormat.channelCount, privacy: .public)")
    }

    func stop() {
        accepting = false
        handler = nil
        levelHandler = nil

        if let ioProcID, aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil
        teardownDevices()
        inputFormat = nil
    }

    private func handle(_ inputData: UnsafePointer<AudioBufferList>) {
        guard accepting, let inputFormat else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputData))
        guard let first = buffers.first, first.mDataByteSize > 0 else { return }

        let bytesPerFrame = Int(inputFormat.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else { return }
        let frames = Int(first.mDataByteSize) / bytesPerFrame
        guard frames > 0,
              let pcm = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frames)),
              let destination = pcm.floatChannelData
        else { return }

        pcm.frameLength = AVAudioFrameCount(frames)
        if inputFormat.isInterleaved {
            if let source = first.mData {
                destination[0].update(from: source.assumingMemoryBound(to: Float.self), count: frames * Int(inputFormat.channelCount))
            }
        } else {
            for channel in 0..<min(Int(inputFormat.channelCount), buffers.count) {
                guard let source = buffers[channel].mData else { continue }
                let count = min(frames, Int(buffers[channel].mDataByteSize) / MemoryLayout<Float>.size)
                destination[channel].update(from: source.assumingMemoryBound(to: Float.self), count: count)
            }
        }

        handler?(pcm)

        let now = Date()
        guard now.timeIntervalSince(lastLevelUpdate) > 0.08 else { return }
        lastLevelUpdate = now
        let level = rms(destination[0], count: frames)
        levelHandler?(level)
    }

    private func teardownDevices() {
        if aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }

    private func excludedProcessIDs() -> [AudioObjectID] {
        let pid = ProcessInfo.processInfo.processIdentifier
        for _ in 0..<15 {
            if let objectID = processObjectID(for: pid) {
                return [objectID]
            }
            usleep(20_000)
        }
        logger.notice("This app has no Core Audio process object yet. Excluding it by bundle ID only.")
        return []
    }

    private func processObjectID(for pid: pid_t) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var qualifier = pid
        var objectID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &qualifier) { qualifierPointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<pid_t>.size),
                qualifierPointer,
                &size,
                &objectID
            )
        }
        guard status == noErr, objectID != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return objectID
    }

    private func streamFormat(of objectID: AudioObjectID, scope: AudioObjectPropertyScope) -> AVAudioFormat? {
        let selector: AudioObjectPropertySelector = scope == kAudioObjectPropertyScopeGlobal
            ? kAudioTapPropertyFormat
            : kAudioDevicePropertyStreamFormat
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var description = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &description)
        guard status == noErr, description.mSampleRate > 0, description.mChannelsPerFrame > 0 else { return nil }
        return AVAudioFormat(streamDescription: &description)
    }

    private func copyStringProperty(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<CFString>.stride)
        var value: CFString = "" as CFString
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { return nil }
        let string = value as String
        return string.isEmpty ? nil : string
    }

    private func rms(_ samples: UnsafePointer<Float>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for index in 0..<count {
            let sample = samples[index]
            sum += sample * sample
        }
        return min(1, sqrt(sum / Float(count)) * 4)
    }
}

enum CaptureError: LocalizedError {
    case failed(String, status: OSStatus)
    case message(String)

    var errorDescription: String? {
        switch self {
        case .failed(let message, let status):
            return "\(message) (\(Self.describe(status))). Allow Audio Dub in System Settings → Privacy & Security → Screen & System Audio Recording, then try again."
        case .message(let message):
            return message
        }
    }

    private static func describe(_ status: OSStatus) -> String {
        let bytes = [
            UInt8((status >> 24) & 0xFF),
            UInt8((status >> 16) & 0xFF),
            UInt8((status >> 8) & 0xFF),
            UInt8(status & 0xFF),
        ]
        if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }), let code = String(bytes: bytes, encoding: .utf8) {
            return code
        }
        return String(status)
    }
}
