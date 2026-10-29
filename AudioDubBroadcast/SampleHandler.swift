import AVFoundation
import CoreMedia
import Darwin
import Foundation
import ReplayKit

/// Forwards another app's audio, such as YouTube, to Audio Dub while a broadcast is running.
final class SampleHandler: RPBroadcastSampleHandler {
    private let lock = NSLock()
    private var socketFD: Int32 = -1
    private var headerRate: Double = 0
    private var lastConnect = Date.distantPast
    private var appBuffers = 0
    private var loggedFormat = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        Self.log("broadcast started")
    }

    override func broadcastFinished() {
        Self.log("broadcast finished after \(appBuffers) app-audio buffers")
        closeSocket()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .audioApp else { return }
        appBuffers += 1
        if !loggedFormat, let format = sampleBuffer.formatDescription,
           let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
            loggedFormat = true
            Self.log("app audio \(description.mSampleRate) Hz, \(description.mChannelsPerFrame) ch, flags \(description.mFormatFlags), bits \(description.mBitsPerChannel)")
        }
        guard let audio = monoSamples(from: sampleBuffer) else {
            if appBuffers % 200 == 1 { Self.log("could not decode app audio buffer") }
            return
        }
        if appBuffers % 400 == 1 {
            let peak = audio.samples.reduce(Float(0)) { max($0, abs($1)) }
            Self.log("buffer \(appBuffers): \(audio.samples.count) frames, peak \(peak)")
        }
        send(rate: audio.rate, samples: audio.samples)
    }

    private static let logQueue = DispatchQueue(label: "com.woojincho.AudioDub.broadcast.log")

    private static func log(_ message: String) {
        logQueue.async {
            guard let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                .appendingPathComponent("broadcast.log") else { return }
            let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }

    private func monoSamples(from sampleBuffer: CMSampleBuffer) -> (rate: Double, samples: [Float])? {
        guard let format = sampleBuffer.formatDescription,
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return nil }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        let channels = Int(description.mChannelsPerFrame)
        guard frames > 0, channels > 0, channels <= 8, description.mSampleRate > 0 else { return nil }

        let isFloat = description.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isInt16 = !isFloat && description.mBitsPerChannel == 16
        let isInt32 = !isFloat && description.mBitsPerChannel == 32
        guard isFloat || isInt16 || isInt32 else { return nil }
        let planar = description.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let bigEndian = description.mFormatFlags & kAudioFormatFlagIsBigEndian != 0

        if !planar {
            return interleavedSamples(from: sampleBuffer, description: description, frames: frames, channels: channels, isFloat: isFloat, isInt16: isInt16, bigEndian: bigEndian)
        }

        let listSize = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size * max(channels - 1, 0)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.assumingMemoryBound(to: AudioBufferList.self)
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: list,
            bufferListSize: listSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        var samples = [Float](repeating: 0, count: frames)

        if isFloat && planar {
            for frame in 0..<frames {
                var sum: Float = 0
                var used = 0
                for buffer in buffers {
                    guard let data = buffer.mData else { continue }
                    let values = data.assumingMemoryBound(to: Float.self)
                    let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                    if frame < count {
                        sum += values[frame]
                        used += 1
                    }
                }
                samples[frame] = used > 0 ? sum / Float(used) : 0
            }
        } else if isFloat, let data = buffers.first?.mData {
            let values = data.assumingMemoryBound(to: Float.self)
            let available = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels {
                    let index = frame * channels + channel
                    if index < available { sum += values[index] }
                }
                samples[frame] = sum / Float(channels)
            }
        } else if isInt16, let data = buffers.first?.mData {
            let values = data.assumingMemoryBound(to: Int16.self)
            let available = Int(buffers[0].mDataByteSize) / MemoryLayout<Int16>.size
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels {
                    let index = planar ? frame : frame * channels + channel
                    if index < available {
                        let raw = UInt16(bitPattern: values[index])
                        let ordered = bigEndian ? UInt16(bigEndian: raw) : raw
                        sum += Float(Int16(bitPattern: ordered)) / Float(Int16.max)
                    }
                }
                samples[frame] = sum / Float(channels)
            }
        } else {
            return nil
        }
        return (description.mSampleRate, samples)
    }

    /// Reads packed, interleaved PCM straight from the sample buffer's data, including big-endian 16-bit audio.
    private func interleavedSamples(
        from sampleBuffer: CMSampleBuffer,
        description: AudioStreamBasicDescription,
        frames: Int,
        channels: Int,
        isFloat: Bool,
        isInt16: Bool,
        bigEndian: Bool
    ) -> (rate: Double, samples: [Float])? {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        let bytesPerSample = isInt16 ? 2 : 4
        let bytesPerFrame = Int(description.mBytesPerFrame) > 0 ? Int(description.mBytesPerFrame) : bytesPerSample * channels
        let available = min(frames, length / max(bytesPerFrame, 1))
        guard available > 0 else { return nil }

        var bytes = [UInt8](repeating: 0, count: available * bytesPerFrame)
        let copied = bytes.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: available * bytesPerFrame, destination: base)
        }
        guard copied == noErr else { return nil }

        var samples = [Float](repeating: 0, count: available)
        let scale = 1 / Float(channels)
        bytes.withUnsafeBytes { raw in
            for frame in 0..<available {
                var sum: Float = 0
                let frameStart = frame * bytesPerFrame
                for channel in 0..<channels {
                    let offset = frameStart + channel * bytesPerSample
                    if isInt16 {
                        let value = raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
                        let ordered = bigEndian ? UInt16(bigEndian: value) : UInt16(littleEndian: value)
                        sum += Float(Int16(bitPattern: ordered)) / Float(Int16.max)
                    } else if isFloat {
                        let value = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                        let ordered = bigEndian ? UInt32(bigEndian: value) : UInt32(littleEndian: value)
                        sum += Float(bitPattern: ordered)
                    } else {
                        let value = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                        let ordered = bigEndian ? UInt32(bigEndian: value) : UInt32(littleEndian: value)
                        sum += Float(Int32(bitPattern: ordered)) / Float(Int32.max)
                    }
                }
                samples[frame] = sum * scale
            }
        }
        return (description.mSampleRate, samples)
    }

    private func send(rate: Double, samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        if socketFD < 0 {
            let now = Date()
            guard now.timeIntervalSince(lastConnect) > 0.4 else { return }
            lastConnect = now
            socketFD = Self.openSocket()
            headerRate = 0
            guard socketFD >= 0 else {
                Self.log("could not reach Audio Dub (errno \(errno))")
                return
            }
            Self.log("connected to Audio Dub")
        }
        if headerRate != rate {
            var bits = rate.bitPattern.littleEndian
            var channels: UInt16 = 1
            var flags: UInt16 = 0
            var header = Data()
            withUnsafeBytes(of: &bits) { header.append(contentsOf: $0) }
            withUnsafeBytes(of: &channels) { header.append(contentsOf: $0) }
            withUnsafeBytes(of: &flags) { header.append(contentsOf: $0) }
            guard writeAll(header) else { return }
            headerRate = rate
        }
        var count = UInt32(samples.count).littleEndian
        var packet = Data()
        withUnsafeBytes(of: &count) { packet.append(contentsOf: $0) }
        samples.withUnsafeBytes { packet.append(contentsOf: $0) }
        if !writeAll(packet) {
            closeSocket()
        }
    }

    private func writeAll(_ data: Data) -> Bool {
        var remaining = data
        while !remaining.isEmpty {
            let written = remaining.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return write(socketFD, base, raw.count)
            }
        if written < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK {
                var pollItem = pollfd(fd: socketFD, events: Int16(POLLOUT), revents: 0)
                if poll(&pollItem, 1, 200) <= 0 { return false }
                continue
            }
            return false
        }
            if written == 0 { return false }
            remaining.removeFirst(written)
        }
        return true
    }

    private func closeSocket() {
        if socketFD >= 0 {
            close(socketFD)
            socketFD = -1
        }
        headerRate = 0
    }

    private static func openSocket() -> Int32 {
        if let path = groupSocketPath(), let fd = connectUnix(path) {
            return fd
        }
        return connectTCP() ?? -1
    }

    private static func groupSocketPath() -> String? {
        guard let path = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.woojincho.AudioDub")?
            .appendingPathComponent("audiodub.sock").path,
              path.utf8.count < 100 else { return nil }
        return path
    }

    private static func connectUnix(_ path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_un()
        memset(&addr, 0, MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        _ = path.withCString { src in
            withUnsafeMutablePointer(to: &addr.sun_path) { dest in
                strncpy(UnsafeMutableRawPointer(dest).assumingMemoryBound(to: CChar.self), src, maxLen - 1)
            }
        }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            return nil
        }
        prepare(fd)
        return fd
    }

    private static func connectTCP() -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_in()
        memset(&addr, 0, MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(47631).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            return nil
        }
        prepare(fd)
        return fd
    }

    private static func prepare(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }
}
