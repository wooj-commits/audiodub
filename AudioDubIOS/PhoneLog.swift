import Foundation

/// Appends short diagnostics to Documents/audiodub.log so the pipeline can be inspected from a Mac.
enum PhoneLog {
    private static let queue = DispatchQueue(label: "com.woojincho.AudioDub.log")
    private static let url: URL? = {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("audiodub.log")
    }()

    static func write(_ message: @autoclosure @escaping () -> String) {
        queue.async {
            guard let url else { return }
            let stamp = ISO8601DateFormatter().string(from: Date())
            let line = "\(stamp) \(message())\n"
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: url)
            }
        }
    }
}
