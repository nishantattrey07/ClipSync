import Foundation
import os.log

/// Centralized logger for ClipSync that writes to both Apple Unified Logging (Console.app / `log` CLI)
/// and a persistent log file at ~/Library/Logs/ClipSync/clipsync.log.
///
/// Usage:
///   AppLogger.shared.info("Started monitoring", category: .clipboard)
///   AppLogger.shared.error("Upload failed", category: .sync, error: someError)
public final class AppLogger {
    public static let shared = AppLogger()
    
    /// Log categories for filtering
    public enum Category: String {
        case clipboard  = "Clipboard"
        case sync       = "Sync"
        case database   = "Database"
        case network    = "Network"
        case ui         = "UI"
        case general    = "General"
    }
    
    private let subsystem = Bundle.main.bundleIdentifier ?? "com.nishantattrey.ClipSync"
    private let logFileURL: URL
    private let fileHandle: FileHandle?
    private let dateFormatter: DateFormatter
    private let queue = DispatchQueue(label: "com.clipsync.logger", qos: .utility)
    private var osLogs: [String: OSLog] = [:]
    
    private init() {
        dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        
        // Create log directory
        let logsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ClipSync", isDirectory: true)
        
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        
        logFileURL = logsDir.appendingPathComponent("clipsync.log")
        
        // Create file if it doesn't exist
        if !FileManager.default.fileExists(atPath: logFileURL.path) {
            FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
        }
        
        // Rotate if > 5 MB
        if let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
           let size = attrs[.size] as? UInt64, size > 5_000_000 {
            let backupURL = logsDir.appendingPathComponent("clipsync.log.old")
            try? FileManager.default.removeItem(at: backupURL)
            try? FileManager.default.moveItem(at: logFileURL, to: backupURL)
            FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
        }
        
        fileHandle = FileHandle(forWritingAtPath: logFileURL.path)
        fileHandle?.seekToEndOfFile()
        
        info("Logger initialized. Log file: \(logFileURL.path)", category: .general)
    }
    
    deinit {
        fileHandle?.closeFile()
    }
    
    // MARK: - Public API
    
    public func info(_ message: String, category: Category = .general) {
        log(level: "INFO", message: message, category: category)
    }
    
    public func warning(_ message: String, category: Category = .general) {
        log(level: "WARN", message: message, category: category)
    }
    
    public func error(_ message: String, category: Category = .general, error: Error? = nil) {
        var msg = message
        if let err = error {
            msg += " | Error: \(err.localizedDescription)"
        }
        log(level: "ERROR", message: msg, category: category)
    }
    
    public func debug(_ message: String, category: Category = .general) {
        #if DEBUG
        log(level: "DEBUG", message: message, category: category)
        #endif
    }
    
    // MARK: - Internal
    
    private func log(level: String, message: String, category: Category) {
        // Write to Apple Unified Logging (shows in Console.app & `log` CLI)
        // This is thread-safe — OSLog is designed for concurrent access.
        let osLog: OSLog
        if let cached = osLogs[category.rawValue] {
            osLog = cached
        } else {
            let newLog = OSLog(subsystem: subsystem, category: category.rawValue)
            osLogs[category.rawValue] = newLog
            osLog = newLog
        }
        switch level {
        case "ERROR":
            os_log(.error, log: osLog, "%{public}@", message)
        case "WARN":
            os_log(.default, log: osLog, "%{public}@", message)
        case "DEBUG":
            os_log(.debug, log: osLog, "%{public}@", message)
        default:
            os_log(.info, log: osLog, "%{public}@", message)
        }
        
        // Write to file — DateFormatter is NOT thread-safe, so all access
        // must happen inside the serialized queue.
        let levelCopy = level
        let categoryCopy = category.rawValue
        queue.async { [weak self] in
            guard let self else { return }
            let timestamp = self.dateFormatter.string(from: Date())
            let line = "[\(timestamp)] [\(levelCopy)] [\(categoryCopy)] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            self.fileHandle?.write(data)
            self.fileHandle?.synchronizeFile()
        }
    }
}
