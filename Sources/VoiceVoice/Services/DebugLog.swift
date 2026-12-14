import Foundation

/// Always-on file logger. Writes to ~/Library/Logs/VoiceVoice/voicevoice.log so we can
/// debug the hotkey path without depending on the unified log (which filters NSLog quietly).
enum DebugLog {
    private static let maxBytes: UInt64 = 5 * 1024 * 1024
    private static let keepBytes: Int = 2 * 1024 * 1024

    private static let logURL: URL = {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("Logs/VoiceVoice", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("voicevoice.log")
    }()

    private static let queue = DispatchQueue(label: "voicevoice.debuglog")
    private static var handle: FileHandle?
    private static var writesSinceCheck = 0
    private static var didInitialTrim = false

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func log(_ message: String) {
        let now = Date()
        queue.async {
            if !didInitialTrim {
                didInitialTrim = true
                trimIfNeeded()
            }
            let line = "\(formatter.string(from: now)) \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            if handle == nil {
                if !FileManager.default.fileExists(atPath: logURL.path) {
                    try? Data().write(to: logURL)
                }
                handle = try? FileHandle(forWritingTo: logURL)
                _ = try? handle?.seekToEnd()
            }
            if let h = handle {
                try? h.write(contentsOf: data)
            } else {
                try? data.write(to: logURL)
            }
            writesSinceCheck += 1
            if writesSinceCheck >= 500 {
                writesSinceCheck = 0
                trimIfNeeded()
            }
        }
        NSLog("VoiceVoice: \(message)")
    }

    /// Удерживает размер лога ≤ 5 МБ, оставляя последние ~2 МБ с начала строки.
    private static func trimIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path),
              let size = attrs[.size] as? UInt64, size > maxBytes else {
            return
        }
        try? handle?.close()
        handle = nil
        guard let fh = try? FileHandle(forReadingFrom: logURL) else { return }
        defer { try? fh.close() }
        let offset = size > UInt64(keepBytes) ? size - UInt64(keepBytes) : 0
        try? fh.seek(toOffset: offset)
        guard var tail = try? fh.readToEnd() else { return }
        if offset > 0, let nl = tail.firstIndex(of: 0x0A), nl + 1 < tail.endIndex {
            tail = tail.subdata(in: (nl + 1)..<tail.endIndex)
        }
        try? tail.write(to: logURL, options: .atomic)
    }
}
