import Foundation

enum HostLog {
    private static let lock = NSLock()
    private static let maxLogBytes: UInt64 = 512 * 1024
    private static let disabled: Bool = {
        let args = ProcessInfo.processInfo.arguments
        return args.contains("--selftest") || args.contains("--selftest-components")
    }()
    private static let logURL: URL = {
        let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library", isDirectory: true)
        return lib.appendingPathComponent("Logs", isDirectory: true).appendingPathComponent("LanDeskHost.log")
    }()
    private static let backupURL: URL = {
        let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library", isDirectory: true)
        return lib.appendingPathComponent("Logs", isDirectory: true).appendingPathComponent("LanDeskHost.log.1")
    }()
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func info(_ message: String) {
        writeLine(level: "INFO", message: message)
    }

    static func error(_ message: String) {
        NSLog("LanDeskHost: %@", message)
        writeLine(level: "ERROR", message: message)
    }

    private static func writeLine(level: String, message: String) {
        guard !disabled else { return }
        lock.lock()
        defer { lock.unlock() }

        let ts = timeFormatter.string(from: Date())
        let line = "\(ts) [Host][\(level)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        let fm = FileManager.default
        let dir = logURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
           let size = attrs[.size] as? UInt64,
           size >= maxLogBytes {
            try? fm.removeItem(at: backupURL)
            try? fm.moveItem(at: logURL, to: backupURL)
        }

        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: data)
            return
        }

        if let handle = try? FileHandle(forWritingTo: logURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        }
    }
}
