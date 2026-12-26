import CryptoKit
import Foundation
import GRDB

struct SkydiveSnapshot: Codable, Sendable, Equatable {
    struct Hour: Codable, Sendable, Equatable {
        let start: Date
        let seconds: Double
        let estimated: Bool
    }

    struct Entry: Codable, Sendable, Equatable {
        let id: String
        let created: Date
        let lastActivity: Date
    }

    let hours: [Hour]
    let tasks: [Entry]
    let speed: String?
    var fingerprint: String?

    static let empty = Self(hours: [], tasks: [], speed: nil)
}

/// Both transports project only timing and task identifiers. Event seconds are shared across task databases.
struct SkydiveSource: Decodable, Sendable {
    struct TaskTiming: Decodable, Sendable {
        let id: String
        let created: Double
        let lastActivity: Double
    }

    var timeZone: String
    var activity: [String: Double] = [:]
    var seconds: [Int] = []
    var tasks: [TaskTiming] = []
    var options: Data?
    var fingerprint: String?

    // Node and GRDB execute the same projections against either the original tables or the retention views.
    static let sql = [
        "activity": """
            SELECT local_hour, total FROM activity WHERE metric='activeSeconds'
                AND typeof(local_hour)='text' AND typeof(total) IN ('integer','real') AND total>0
            """,
        "history_items": """
            SELECT DISTINCT CAST(created AS INTEGER) AS second FROM SOURCE
            WHERE kind IN ('command','command_result','reasoning') AND created BETWEEN 1 AND 253402300799
            """,
        "tasks": """
            SELECT CAST(id AS TEXT) AS id, json_extract(record,'$.created') AS created,
                   MAX(json_extract(record,'$.created'),
                       CASE WHEN json_type(record,'$.activated') IN ('integer','real') THEN json_extract(record,'$.activated') ELSE 0 END,
                       CASE WHEN json_type(record,'$.deactivated') IN ('integer','real') THEN json_extract(record,'$.deactivated') ELSE 0 END,
                       CASE WHEN json_type(record,'$.changed') IN ('integer','real') THEN json_extract(record,'$.changed') ELSE 0 END) AS lastActivity
            FROM SOURCE WHERE json_valid(record) AND id IS NOT NULL AND json_extract(record,'$.created') BETWEEN 1 AND 253402300799
            """
    ]

    func snapshot() throws -> SkydiveSnapshot {
        guard !activity.isEmpty || !seconds.isEmpty || !tasks.isEmpty else { return .empty }
        guard let zone = TimeZone(identifier: timeZone) else { throw DeviceSourceFailure.invalidResponse }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd'T'HH"

        var hours: [String: SkydiveSnapshot.Hour] = [:]
        for (key, value) in activity {
            guard value.isFinite, value > 0, let start = formatter.date(from: key),
                  formatter.string(from: start) == key else { continue }
            hours[key] = .init(start: start, seconds: value, estimated: false)
        }
        // Count occupied seconds once, bridging short gaps within a source-local day. An
        // interval crossing an hour contributes to both hours, even if just one has native data.
        var previous: Int?
        var interval: DateInterval?
        var key = ""
        var estimated: [String: Int] = [:]
        for second in seconds.sorted() where second > 0 && second != previous {
            try Task.checkCancellation()
            let date = Date(timeIntervalSince1970: Double(second))
            var first = second
            if let previous, second - previous <= 5, let interval,
               date < interval.end || calendar.isDate(interval.start, inSameDayAs: date) {
                first = previous + 1
            }
            for value in first...second {
                let instant = Date(timeIntervalSince1970: Double(value))
                if instant >= (interval?.end ?? .distantPast) {
                    interval = calendar.dateInterval(of: .hour, for: instant)
                    key = formatter.string(from: instant)
                }
                if hours[key] == nil { estimated[key, default: 0] += 1 }
            }
            previous = second
        }
        for (key, value) in estimated {
            guard let start = formatter.date(from: key) else { continue }
            hours[key] = .init(start: start, seconds: Double(value), estimated: true)
        }
        let entries = tasks.map { row in
            SkydiveSnapshot.Entry(id: row.id, created: Date(timeIntervalSince1970: row.created),
                lastActivity: Date(timeIntervalSince1970: row.lastActivity))
        }
        return SkydiveSnapshot(hours: hours.values.sorted { $0.start < $1.start }, tasks: entries, speed: speed, fingerprint: fingerprint)
    }

    private var speed: String? {
        // The defaults plist lists available speeds, not the selection for each historical session.
        guard let options, let values = try? PropertyListSerialization.propertyList(from: options, format: nil) as? [[String: Any]],
              values.count == 1, let label = values[0]["label"] as? String else { return nil }
        switch label {
        case "Default": return "default"
        case "Fastest": return "fastest"
        default: return nil
        }
    }

    static func profileDirectories(home: URL) -> (tasks: URL, activity: URL) {
        let library = home.appendingPathComponent("Library")
        return (library.appendingPathComponent("Application Support/com.openai.sky.dive/Tasks"),
                library.appendingPathComponent("Group Containers/2DC432GLL2.com.openai.sky.Skydive/Library/Application Support/LocalInputStatistics"))
    }

    static func read(root: URL, home: URL?, previous: String? = nil) throws -> SkydiveSnapshot {
        var source = SkydiveSource(timeZone: TimeZone.current.identifier)
        let manager = FileManager.default
        let sky = root.appendingPathComponent("skydive")
        var locations = [(sky.appendingPathComponent("tasks"), sky.appendingPathComponent("LocalInputStatistics"), root)]
        if let home {
            let profile = profileDirectories(home: home)
            locations.append((profile.tasks, profile.activity, home))
            let prefs = home.appendingPathComponent("Library/Preferences/com.openai.sky.dive.plist")
            if let data = try? Data(contentsOf: prefs),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let startup = plist["skydive.startupModels"] as? [String: Any],
               let models = startup["models"] as? [String: Any], let options = models["options"] {
                source.options = try? PropertyListSerialization.data(fromPropertyList: options, format: .binary, options: 0)
            }
        }
        var databases: [(file: URL, base: URL)] = []
        var activityUnavailable = false
        for (tasks, stats, base) in locations {
            let activity = stats.appendingPathComponent("activity.sqlite3")
            if manager.fileExists(atPath: activity.path) {
                do { try source.collect(activity, under: base, taskStore: nil) }
                catch DeviceSourceFailure.invalidPath { throw DeviceSourceFailure.invalidPath }
                catch {
                    try Task.checkCancellation()
                    // macOS can deny access to the group container independently of the task stores.
                    activityUnavailable = true
                    ActivityLog.record("sync.skydive.activity", result: "failure", reason: "inaccessible")
                }
            }
            guard manager.fileExists(atPath: tasks.path) else { continue }
            guard tasks.resolvingSymlinksInPath().path.hasPrefix(base.resolvingSymlinksInPath().path + "/") else {
                throw DeviceSourceFailure.invalidPath
            }
            func folders(_ path: URL) throws -> [URL] {
                try manager.contentsOfDirectory(at: path, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: .skipsHiddenFiles).filter {
                        let values = try $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                        return values.isDirectory == true && values.isSymbolicLink != true
                    }
            }
            for folder in try folders(tasks) {
                let primary = folder.appendingPathComponent("primary.sqlite3")
                if manager.fileExists(atPath: primary.path) {
                    databases.append((primary, base))
                } else {
                    for child in try folders(folder) {
                        let db = child.appendingPathComponent("primary.sqlite3")
                        if manager.fileExists(atPath: db.path) {
                            databases.append((db, base))
                        }
                    }
                }
            }
        }
        // A second can occur in several stores. Skip the whole set only when all inputs match.
        if !databases.isEmpty || !source.activity.isEmpty {
            source.fingerprint = try? source.inputFingerprint(databases.map(\.file))
            if let previous, previous == source.fingerprint { return .empty }
        }
        for (file, base) in databases {
            try source.collect(file, under: base, taskStore: file.deletingLastPathComponent().lastPathComponent)
        }
        if activityUnavailable && source.activity.isEmpty && source.seconds.isEmpty {
            throw DeviceSourceFailure.inaccessible
        }
        return try source.snapshot()
    }

    private func inputFingerprint(_ databases: [URL]) throws -> String {
        var files: [DeviceSourceFile] = []
        for file in databases {
            files.append(try DeviceWorker.describe(file, path: file.path))
            let wal = file.path + "-wal"
            if FileManager.default.fileExists(atPath: wal) {
                files.append(try DeviceWorker.describe(URL(fileURLWithPath: wal), path: wal))
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var data = try encoder.encode(files.sorted { $0.path < $1.path })
        // Access to native hours can change without a file modification.
        data.append(try encoder.encode(activity))
        data.append(contentsOf: "\(timeZone):\(speed ?? "")".utf8)
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }

    private mutating func collect(_ file: URL, under root: URL, taskStore: String?) throws {
        try Task.checkCancellation()
        let url = file.resolvingSymlinksInPath()
        guard url.path.hasPrefix(root.resolvingSymlinksInPath().path + "/") else { throw DeviceSourceFailure.invalidPath }
        guard try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
            throw DeviceSourceFailure.unsupported
        }
        let queue = try CodexSourceDatabase.open(url, busyTimeout: 0.25, recoverCheckpointedWAL: true)
        defer { try? queue.close() }
        try queue.read { db in
            guard let taskStore else {
                for row in try Row.fetchAll(db, sql: Self.sql["activity"]!) {
                    activity[row["local_hour"]] = row["total"]
                }
                return
            }
            let tables = Set(try String.fetchAll(db, sql: "SELECT name FROM sqlite_schema WHERE type IN ('table','view')"))
            for key in ["tasks", "history_items"] {
                let name = tables.contains("retained_" + key) ? "retained_" + key : key
                guard tables.contains(name) else { continue }
                let query = Self.sql[key]!.replacingOccurrences(of: "SOURCE", with: name)
                if key == "history_items" {
                    seconds += try Int.fetchAll(db, sql: query)
                } else {
                    for row in try Row.fetchAll(db, sql: query) {
                        let id: String = row["id"]
                        tasks.append(TaskTiming(id: taskStore + "/" + id, created: row["created"], lastActivity: row["lastActivity"]))
                    }
                }
            }
        }
    }
}
