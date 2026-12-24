import Foundation
import Testing
@testable import TokenTickCore

struct ActivityLogTests {
    @Test func detachedRequestsPreserveTheTriggeringBatch() async throws {
        let worker = ActivityLog.$batch.withValue("anonymous") {
            ActivityLog.detached(priority: .utility) {
                try await ActivityLog.detached(priority: .utility) { ActivityLog.batch }.value
            }
        }
        #expect(try await worker.value == "anonymous")
        #expect(ActivityLog.batch == nil)
    }

    @Test func appendsJSONLinesAndExpiresOnlyOldLogFiles() throws {
        let files = FileManager.default
        let logs = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: logs) }
        let calendar = Calendar(identifier: .gregorian)
        let day = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
        let today = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 12)))
        for offset in [-7, -6, 0, 0] {
            let time = try #require(calendar.date(byAdding: .day, value: offset, to: today))
            try ActivityLog.append(.init(timestamp: time, batch: "abc", operation: "api.limits", result: "success",
                                         reason: nil, durationMS: 12, count: 1, code: 200), to: logs)
            if offset == -7 { try Data().write(to: logs.appendingPathComponent("notes.jsonl")) }
        }
        let file = logs.appendingPathComponent(today.formatted(day) + ".jsonl")
        #expect(try files.contentsOfDirectory(atPath: logs.path).sorted() == ["2026-12-18.jsonl", "2026-12-24.jsonl", "notes.jsonl"])
        #expect(try files.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
        for line in lines {
            let row = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            #expect(row["timestamp"] as? String == today.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            #expect(row["batch"] as? String == "abc")
            #expect(row["durationMS"] as? Int == 12)
            #expect(row["reason"] == nil)
        }
    }

    @Test func marksTruncationOnceAndResumesTheNextDay() throws {
        let files = FileManager.default
        let logs = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: logs) }
        let calendar = Calendar(identifier: .gregorian)
        let today = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 12)))
        func write(_ date: Date) throws {
            try ActivityLog.append(.init(timestamp: date, batch: nil, operation: "sync", result: "started",
                                         reason: "startup", durationMS: nil, count: nil, code: nil), to: logs)
        }
        try write(today)
        let file = logs.appendingPathComponent("2026-12-24.jsonl")
        var bytes = try Data(contentsOf: file)
        let row = bytes
        while bytes.count < ActivityLog.dailyLimit - 1024 { bytes.append(row) }
        bytes.removeLast(row.count)
        try bytes.write(to: file)
        try write(today)
        try write(today)
        let contents = try Data(contentsOf: file)
        #expect(contents.count <= ActivityLog.dailyLimit)
        let output = String(decoding: contents, as: UTF8.self)
        #expect(output.split(separator: "\n").last?.contains("daily_limit") == true)
        #expect(output.components(separatedBy: "daily_limit").count == 2)
        try write(#require(calendar.date(byAdding: .day, value: 1, to: today)))
        let next = try String(contentsOf: logs.appendingPathComponent("2026-12-25.jsonl"), encoding: .utf8)
        #expect(next.split(separator: "\n").count == 1)
    }
}
