import Foundation

/// A login item has no terminal, so messages also go to
/// ~/Library/Logs/Mac Puppet Helper.log.
enum Log {
    static let file = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/Mac Puppet Helper.log")
    private static let queue = DispatchQueue(label: "log")

    static func write(_ line: String) {
        queue.async {
            let data = Data((line + "\n").utf8)
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
            // Start over rather than grow without limit.
            guard let size, size < 1_000_000, let handle = try? FileHandle(forWritingTo: file) else {
                try? data.write(to: file)
                return
            }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }
}

func log(_ message: String) {
    let line = "\(Date().formatted(date: .abbreviated, time: .standard)) \(message)"
    print(line)
    fflush(stdout)
    Log.write(line)
}
