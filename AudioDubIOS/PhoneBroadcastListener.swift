import AVFoundation
import Darwin
import Foundation
import os

/// Receives audio from the broadcast extension while a video is playing on this iPhone.
final class PhoneBroadcastListener {
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onConnected: (() -> Void)?
    var onDisconnected: (() -> Void)?

    private let queue = DispatchQueue(label: "com.woojincho.AudioDub.broadcast")
    private let state = OSAllocatedUnfairLock(initialState: false)
    private var listenFD: Int32 = -1
    private var clientFD: Int32 = -1

    func start() {
        state.withLock { $0 = true }
        queue.async { [weak self] in
            self?.listen()
        }
    }

    func stop() {
        state.withLock { $0 = false }
        if clientFD >= 0 { shutdown(clientFD, SHUT_RDWR) }
        if listenFD >= 0 { shutdown(listenFD, SHUT_RDWR) }
    }

    private var isRunning: Bool {
        state.withLock { $0 }
    }

    private func listen() {
        let fd: Int32
        let socketPath: String?
        if let path = Self.groupSocketPath(), let unixFD = Self.bindUnix(path) {
            fd = unixFD
            socketPath = path
            PhoneLog.write("listener: unix socket ready")
        } else if let tcpFD = Self.bindTCP() {
            fd = tcpFD
            socketPath = nil
            PhoneLog.write("listener: tcp 127.0.0.1:47631 ready")
        } else {
            PhoneLog.write("listener: could not bind (errno \(errno))")
            return
        }
        listenFD = fd
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        while isRunning {
            var pollItem = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollItem, 1, 250)
            if ready <= 0 { continue }
            let client = accept(fd, nil, nil)
            if client < 0 { continue }
            clientFD = client
            PhoneLog.write("listener: broadcast connected")
            DispatchQueue.main.async { [weak self] in self?.onConnected?() }
            readClient(client)
            PhoneLog.write("listener: broadcast disconnected")
            close(client)
            if clientFD == client { clientFD = -1 }
            DispatchQueue.main.async { [weak self] in self?.onDisconnected?() }
        }
        closeAll()
        if let socketPath { unlink(socketPath) }
    }

    private static func groupSocketPath() -> String? {
        guard let path = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.woojincho.AudioDub")?
            .appendingPathComponent("audiodub.sock").path,
              path.utf8.count < 100 else { return nil }
        return path
    }

    private static func bindUnix(_ path: String) -> Int32? {
        unlink(path)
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
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 1) == 0 else {
            close(fd)
            unlink(path)
            return nil
        }
        return fd
    }

    private static func bindTCP() -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        memset(&addr, 0, MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(47631).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 1) == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    private func readClient(_ fd: Int32) {
        guard let header = readExact(fd, count: 12), header.count == 12 else { return }
        let rateBits = header.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        let rate = Double(bitPattern: UInt64(littleEndian: rateBits))
        guard rate > 0, rate < 200_000 else {
            PhoneLog.write("listener: bad header rate \(rate)")
            return
        }
        PhoneLog.write("listener: audio at \(Int(rate)) Hz")
        var delivered = 0
        while isRunning {
            guard let countData = readExact(fd, count: 4), countData.count == 4 else { return }
            let frames = Int(UInt32(littleEndian: countData.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
            guard frames > 0, frames < 48_000 else { return }
            guard let payload = readExact(fd, count: frames * MemoryLayout<Float>.size) else { return }
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                  let channel = buffer.floatChannelData else { return }
            buffer.frameLength = AVAudioFrameCount(frames)
            payload.withUnsafeBytes { raw in
                guard let source = raw.baseAddress?.assumingMemoryBound(to: Float.self) else { return }
                channel[0].update(from: source, count: frames)
            }
            delivered += 1
            if delivered == 1 || delivered % 500 == 0 {
                PhoneLog.write("listener: \(delivered) buffers, last \(frames) frames")
            }
            onBuffer?(buffer)
        }
    }

    private func readExact(_ fd: Int32, count: Int) -> Data? {
        var data = Data(capacity: count)
        var tmp = [UInt8](repeating: 0, count: min(count, 16_384))
        while data.count < count {
            if !isRunning { return nil }
            let wanted = min(tmp.count, count - data.count)
            let readCount = tmp.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base, wanted)
            }
            if readCount < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    var pollItem = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    if poll(&pollItem, 1, 250) <= 0 { continue }
                    continue
                }
                return nil
            }
            if readCount == 0 { return nil }
            data.append(contentsOf: tmp.prefix(readCount))
        }
        return data
    }

    private func closeAll() {
        if clientFD >= 0 {
            close(clientFD)
            clientFD = -1
        }
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
    }
}
