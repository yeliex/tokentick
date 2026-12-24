import Darwin
import Foundation
import Synchronization

public enum ActivityLog {
    @TaskLocal public static var batch: String?

    // Detached workers must carry the same anonymous ID across collection and transport.
    static func detached<Value: Sendable>(priority: TaskPriority,
                                          operation: @escaping @Sendable () async throws -> Value) -> Task<Value, Error> {
        let id = batch ?? UUID().uuidString
        return Task.detached(priority: priority) {
            try await $batch.withValue(id) { try await operation() }
        }
    }

    private static let directory = Mutex<URL?>(nil)
    private static let queue = DispatchQueue(label: "com.yeliex.tokentick.activity", qos: .utility)
    static let dailyLimit = 1_048_576

    struct Entry: Encodable, Sendable {
        let timestamp: Date
        let batch: String?
        let operation: String
        let result: String
        let reason: String?
        let durationMS: Int?
        let count: Int?
        let code: Int?
    }

    public static func start(directory: URL) {
        let logs = directory.appendingPathComponent("Logs", isDirectory: true)
        queue.async { try? prepare(logs, at: Date()) }
        self.directory.withLock { $0 = logs }
    }

    /// Use fixed labels and anonymous batch IDs only. Do not pass error text, URLs or user data.
    public static func record(_ operation: String, result: String, reason: String? = nil, durationMS: Int? = nil,
                              count: Int? = nil, code: Int? = nil) {
        guard let logs = directory.withLock({ $0 }) else { return }
        let entry = Entry(timestamp: Date(), batch: batch, operation: operation, result: result,
                          reason: reason, durationMS: durationMS, count: count, code: code)
        queue.async { try? append(entry, to: logs) }
    }

    private static func prepare(_ logs: URL, at date: Date) throws {
        let files = FileManager.default
        try files.createDirectory(at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let calendar = Calendar(identifier: .gregorian)
        let day = Date.ISO8601FormatStyle(timeZone: calendar.timeZone).year().month().day()
        guard let oldest = calendar.date(byAdding: .day, value: -6, to: date) else { return }
        let cutoff = oldest.formatted(day)
        for url in try files.contentsOfDirectory(at: logs, includingPropertiesForKeys: [.isRegularFileKey]) {
            let name = url.lastPathComponent
            guard name < cutoff, name.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}\.jsonl/) != nil,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            try? files.removeItem(at: url)
        }
    }

    static func append(_ entry: Entry, to logs: URL) throws {
        let date = entry.timestamp.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        let file = logs.appendingPathComponent(date + ".jsonl")
        if !FileManager.default.fileExists(atPath: file.path) { try prepare(logs, at: entry.timestamp) }
        let descriptor = open(file.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        // Reserve room for the last event and a marker so partial days are visible when counting requests.
        guard size < dailyLimit - 1024 else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        var line = try encoder.encode(entry)
        line.append(0x0a)
        guard line.count <= 768 else { return }
        if Int(size) + line.count >= dailyLimit - 1024 {
            let marker = Entry(timestamp: entry.timestamp, batch: nil, operation: "log", result: "truncated",
                               reason: "daily_limit", durationMS: nil, count: nil, code: nil)
            line.append(try encoder.encode(marker))
            line.append(0x0a)
        }
        try handle.write(contentsOf: line)
    }
}
