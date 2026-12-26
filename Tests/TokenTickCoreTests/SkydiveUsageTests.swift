import Foundation
import GRDB
import Testing
@testable import TokenTickCore

struct SkydiveUsageTests {
    @Test func replaceEstimatesWithoutChangingAnEarlierAccountOrTokenCache() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let start = Date(timeIntervalSince1970: 3600)
        func sample(_ seconds: Double, estimated: Bool = true, speed: String? = "default") -> SkydiveSnapshot {
            .init(hours: [.init(start: start, seconds: seconds, estimated: estimated)], tasks: [], speed: speed)
        }
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO usage(source_line,rollout_id,account_id,source,occurred_at,total_tokens,amount,input_amount,api_amount,api_input_amount)
                VALUES (1,'log','a','local',3605,10,100,100,200,200)
                """)
        }
        var query = UsageQuery(grouping: .total, timezone: "UTC")
        _ = try store.rebuildStatistics(timezone: "UTC")
        let revision = try store.status().factsRevision
        #expect(try store.saveSkydive(sample(90), device: "local", accountID: "a"))
        #expect(try !store.saveSkydive(sample(90), device: "local", accountID: "b"))
        #expect(try !store.saveSkydive(sample(10), device: "local", accountID: "b"))
        #expect(try store.status().factsRevision == revision + 1)
        let initial = try #require(try store.usageReport(query).rows.first)
        #expect(initial.skydiveEstimatedSeconds == 90 && initial.knownAmountNanoUSD == 3_000_000_100)
        #expect(try store.saveSkydive(sample(30.75, estimated: false, speed: nil), device: "local", accountID: "b"))
        #expect(try !store.saveSkydive(sample(120), device: "local", accountID: "b"))
        let native = try #require(try store.usageReport(query).rows.first)
        #expect(native.skydiveSeconds == 30.75 && native.skydiveEstimatedSeconds == 0)
        #expect(native.knownAmountNanoUSD == 1_025_000_100 && native.apiKnownAmountNanoUSD == 1_025_000_200)
        #expect(native.totalTokens == 10 && native.records == 1 && native.inputAmountNanoUSD == 100)
        let cloud = CloudModelUsage(clientID: "CODEX_WEB", model: "cloud", tokens: 100, input: nil,
            cached: nil, output: nil, credits: nil, amountNanoUSD: 500, inferredFromLocalClient: false)
        try store.saveCloudUsage(accountID: "a", days: [.init(accountID: "a", date: "1970-01-01", models: [cloud])], fetchedAt: start)
        let combined = try store.overviewReport(period: .all, query: query, sections: .all, source: .combined)
        #expect(combined.total?.skydiveSeconds == 30.75 && combined.total?.totalTokens == 110)
        #expect(combined.total?.knownAmountNanoUSD == 1_025_000_600 && combined.total?.apiKnownAmountNanoUSD == 1_025_000_700)
        #expect(combined.models.first { $0.group == "Skydive" }?.skydiveSeconds == 30.75)
        let onlyCloud = try store.overviewReport(period: .all, query: query, sections: .total, source: .cloud)
        #expect(onlyCloud.total?.knownAmountNanoUSD == 500 && onlyCloud.total?.skydiveSeconds == nil)
        query.account = .account("a")
        query.filters.device = .value("local")
        #expect(try store.usageReport(query).rows.first == native)
        query.account = .account("b")
        #expect(try store.usageReport(query).rows.isEmpty)
        #expect(try store.usageFilterOptions().models == ["Skydive"])
        #expect(try SkydivePricing.amount(seconds: 1, speed: "fastest") == 333_333_333)
        #expect(try SkydivePricing.amount(seconds: 60, speed: "fastest") == 20_000_000_000)
        #expect(try SkydivePricing.amount(seconds: 60, speed: "ambiguous") == nil)
    }

    @Test func unpricedActivityStaysVisibleAndFailedWritesRollBack() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let device = UUID().uuidString
        let date = Date(timeIntervalSince1970: 3600)
        let hour = SkydiveSnapshot.Hour(start: date, seconds: 60, estimated: true)
        let bad = SkydiveSnapshot.Hour(start: date.addingTimeInterval(3600), seconds: 1e12, estimated: false)
        let task = SkydiveSnapshot.Entry(id: "t", created: date, lastActivity: date)
        #expect(throws: PriceError.amountOverflow) {
            try store.saveSkydive(.init(hours: [hour,bad], tasks: [], speed: "default", fingerprint: "failed"),
                                  device: device, accountID: "a")
        }
        #expect(try store.usageRecords().rows.isEmpty)
        #expect(try store.skydiveFingerprint(device: device, sourceRevision: 0) == nil)
        try store.saveSkydive(.init(hours: [hour], tasks: [task], speed: nil, fingerprint: "saved"), device: device, accountID: nil)
        try store.removeDeviceData(device: device, deleteUsage: false)
        #expect(try store.skydiveFingerprint(device: device, sourceRevision: 0) == "saved")
        let query = UsageQuery(grouping: .model, timezone: "UTC", account: .unknown)
        let unpriced = try #require(try store.usageReport(query).rows.first)
        #expect(unpriced.knownAmountNanoUSD == nil && unpriced.apiKnownAmountNanoUSD == nil)
        #expect(unpriced.reportedTokens == nil && unpriced.skydiveSeconds == 60)
        #expect(try store.usageFilterOptions(query).devices == [device])
        try store.saveSkydive(.init(hours: [hour], tasks: [task], speed: "default"), device: device, accountID: "b")
        #expect(try store.usageReport(query).rows.first?.knownAmountNanoUSD == 2_000_000_000)
        try store.removeDeviceData(device: device, deleteUsage: true)
        #expect(try store.skydiveFingerprint(device: device, sourceRevision: 0) == nil)
        #expect(try store.usageRecords().rows.isEmpty)
        #expect(try store.status().tables["skydive_tasks"] == 0)
    }

    @Test func cycleUsesHourStartAndRefreshesWhenAnEstimateIsReplaced() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let date = Date(timeIntervalSince1970: 3600)
        try store.observeWeeklyLimits([CurrentLimitSnapshot(accountID: "a", observedAt: 3600, source: "local",
            scopeKey: "account:a", windows: [.init(limitID: "codex", kind: "secondary", usedPercent: 10,
                durationMinutes: 10080, resetsAt: 7200)], sourceJSON: "{}", turnStartedAt: 3600)])
        let hours = [date, date.addingTimeInterval(3600)].map { SkydiveSnapshot.Hour(start: $0, seconds: 60, estimated: true) }
        try store.saveSkydive(.init(hours: hours, tasks: [], speed: "default"), device: "local", accountID: "a")
        let current = try #require(try store.currentWeeklyLimitUsage(accountID: "a", resetsAt: 7200))
        #expect(current.requestCount == 0 && current.totalTokens == 0)
        #expect(current.knownAmountNanoUSD == 2_000_000_000 && current.apiKnownAmountNanoUSD == 2_000_000_000)
        let end = Date(timeIntervalSince1970: 7200)
        try store.saveCompletedWeeklyCycles(now: end)
        #expect(try store.weeklyLimitHistory().rows.first?.amountNanoUSD == current.amountNanoUSD)
        try store.saveSkydive(.init(hours: [.init(start: date, seconds: 15, estimated: false)], tasks: [],
            speed: "default"), device: "local", accountID: "a")
        try store.saveCompletedWeeklyCycles(now: end)
        #expect(try store.weeklyLimitHistory().rows.first?.amountNanoUSD == 500_000_000)
    }
}
