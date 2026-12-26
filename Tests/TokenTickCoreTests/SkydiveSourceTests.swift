import Foundation
import GRDB
import Testing
@testable import TokenTickCore

struct SkydiveSourceTests {
    @Test func activityAndTaskWritesRequestOnlyMetadata() {
        let root = "/fixture/.codex"
        let profile = ["/fixture/Tasks", "/fixture/LocalInputStatistics"]
        for path in [root + "/skydive/tasks/id/primary.sqlite3", profile[0] + "/id/primary.sqlite3",
                     profile[1] + "/activity.sqlite3"] {
            func change(_ suffix: String) -> CodexLogChanges? {
                CodexLogChanges.events(root: root, paths: [path + suffix], flags: [0], skydive: profile)
            }
            #expect(change("") == CodexLogChanges())
            #expect(change("-wal") == CodexLogChanges())
            #expect(change("-shm") == nil)
        }
        let unrelated = CodexLogChanges.events(root: root, paths: [profile[1] + "/activity.sqlite3"], flags: [0])
        #expect(unrelated == nil)
    }

    @Test func localDaysAndHoursRespectNativeSamplesAndShortGaps() throws {
        let start = try #require(DateParsing.parseTimestamp("2025-12-31T16:00:00Z"))
        var source = SkydiveSource(timeZone: "Asia/Shanghai")
        source.seconds = [3603, 3598, -2, 2, 3598, 3609].map { Int(start.timeIntervalSince1970) + $0 }
        let estimated = try source.snapshot()
        #expect(estimated.hours.map(\.seconds) == [1, 3, 5])
        #expect(estimated.hours.allSatisfy { $0.estimated })
        source.activity = ["2026-01-01T01": 0.75, "2026-01-01T03": 9.5]
        let result = try source.snapshot()
        #expect(result.hours.map(\.seconds) == [1, 3, 0.75, 9.5])
        #expect(result.hours.map(\.estimated) == [true, true, false, false])
        #expect(result.hours[2].start == start.addingTimeInterval(3600))
    }

    @Test func windowsModelOptionsUseDisplaySpeedInsteadOfInternalFastID() throws {
        var source = SkydiveSource(timeZone: "UTC", seconds: [1])
        source.options = Data("""
            <plist><array><dict><key>id</key><string>fast</string><key>model</key><string>sd-fast</string>
              <key>label</key><string>Default</string></dict></array></plist>
            """.utf8)
        #expect(try source.snapshot().speed == "default")
    }

    @Test func readsOnlyTheSelectedProfileAndRetainedTasks() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = home.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let library = home.appendingPathComponent("Library")
        try createTaskStore(at: library.appendingPathComponent("Application Support/com.openai.sky.dive/Tasks/mac"), retained: true)
        let stats = library.appendingPathComponent("Group Containers/2DC432GLL2.com.openai.sky.Skydive/Library/Application Support/LocalInputStatistics")
        try FileManager.default.createDirectory(at: stats, withIntermediateDirectories: true)
        let db = try DatabaseQueue(path: stats.appendingPathComponent("activity.sqlite3").path)
        try db.write { db in
            try db.execute(sql: """
                CREATE TABLE activity(local_hour TEXT,metric TEXT,total REAL);
                INSERT INTO activity VALUES ('2026-01-01T00','activeSeconds',36.25),('2026-01-01T00','clicks',5);
                """)
        }
        try db.close()
        let preferences = library.appendingPathComponent("Preferences/com.openai.sky.dive.plist")
        try FileManager.default.createDirectory(at: preferences.deletingLastPathComponent(), withIntermediateDirectories: true)
        func writeOptions(_ labels: [String]) throws {
            let models = ["options": labels.map { ["label": $0] }]
            let plist = ["skydive.startupModels": ["models": models]]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: preferences)
        }
        try writeOptions(["Default"])
        #expect(try SkydiveSource.read(root: root, home: nil) == .empty)
        let result = try SkydiveSource.read(root: root, home: home)
        #expect(result.speed == "default")
        #expect(result.hours.filter { !$0.estimated }.map(\.seconds) == [36.25])
        #expect(result.tasks.map(\.id) == ["mac/7"])
        #expect(result.tasks.first?.lastActivity.timeIntervalSince1970 == 106)
        #expect(result.hours.filter(\.estimated).map(\.seconds) == [6])
        try writeOptions(["Default", "Fastest"])
        let updated = try SkydiveSource.read(root: root, home: home, previous: result.fingerprint)
        #expect(updated.speed == nil && updated.hours == result.hours)
        let activity = stats.appendingPathComponent("activity.sqlite3")
        let original = try Data(contentsOf: activity)
        try Data("unavailable".utf8).write(to: activity)
        let fallback = try SkydiveSource.read(root: root, home: home, previous: updated.fingerprint)
        #expect(fallback.hours.map(\.seconds) == [6] && fallback.hours.first?.estimated == true)
        #expect(try SkydiveSource.read(root: root, home: home, previous: fallback.fingerprint) == .empty)
        try original.write(to: activity)
        #expect(try SkydiveSource.read(root: root, home: home, previous: fallback.fingerprint).hours == updated.hours)
    }

    @Test func readsNestedStoresWithoutTaskOrEventBodies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("skydive/tasks/account/store")
        try createTaskStore(at: directory, retained: false)
        let writer = try DatabasePool(path: directory.appendingPathComponent("primary.sqlite3").path)
        let source = try LocalFileSource(root: root)
        let local = try await source.skydive(previous: nil)
        #expect(local.tasks.map(\.id) == ["store/7", "store/8"])
        #expect(local.hours.map(\.seconds) == [7])
        #expect(local.speed == nil)
        guard case .skydive(let folder) = try DeviceWorker.execute(.skydive(local.fingerprint), root: root) else {
            Issue.record("Missing Skydive worker reply")
            return
        }
        #expect(folder == .empty)
        if let node = ProcessInfo.processInfo.environment["TOKENTICK_TEST_NODE"] {
            var environment = ProcessInfo.processInfo.environment
            environment["HOME"] = root.path
            environment["CODEX_HOME"] = root.path
            func read(_ previous: String?) async throws -> SkydiveSource {
                let request = SSHMetadataQuery.Request(operation: "skydive", root: root.path, fingerprint: previous)
                let output = try await DeviceCommand.run(executable: URL(fileURLWithPath: node), arguments: ["-"],
                    input: SSHMetadataQuery.input(request), environment: environment)
                #expect(output.status == 0)
                #expect(!String(decoding: output.output, as: UTF8.self).contains("private"))
                return try SSHMetadataQuery.decode(output.output, as: SkydiveSource.self)
            }
            let remote = try await read(nil).snapshot()
            #expect(remote.hours == local.hours && remote.tasks == local.tasks && remote.speed == local.speed)
            let unchanged = try await read(remote.fingerprint)
            #expect(unchanged.seconds.isEmpty && unchanged.tasks.isEmpty)
        }
        try await writer.write { try $0.execute(sql: "INSERT INTO history_items VALUES ('command',202,NULL)") }
        let updated = try await source.skydive(previous: local.fingerprint)
        #expect(updated.hours.map(\.seconds) == [8])
    }

    private func createTaskStore(at directory: URL, retained: Bool) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let queue = try DatabaseQueue(path: directory.appendingPathComponent("primary.sqlite3").path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE tasks(id INTEGER PRIMARY KEY,record BLOB);
                INSERT INTO tasks VALUES (7,'{"title":"private","created":100,"activated":100,"deactivated":105,"changed":106}'),
                    (8,'{"created":200}');
                CREATE TABLE history_items(kind TEXT,created REAL,record BLOB);
                INSERT INTO history_items VALUES ('command',100.5,'private'),('command_result',100.65,NULL),
                    ('reasoning',105.6,NULL),('user_text',120,NULL),('reasoning',201,NULL);
                """)
            if retained {
                try db.execute(sql: """
                    CREATE VIEW retained_tasks AS SELECT * FROM tasks WHERE id=7;
                    CREATE VIEW retained_history_items AS SELECT * FROM history_items WHERE created<200;
                    """)
            }
        }
        try queue.close()
    }
}
