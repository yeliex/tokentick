import Foundation
import GRDB
import Testing
@testable import TokenTickCore

struct SkydiveRecordTests {
    @Test func dailyGroupsPageWithConversationsAndKeepHourlyDrilldownsScoped() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let midnight = try #require(DateParsing.parseTimestamp("2026-12-23T16:00:00Z"))
        func hour(_ offset: Int, seconds: Double, estimated: Bool = false) -> SkydiveSnapshot.Hour {
            .init(start: midnight.addingTimeInterval(Double(offset) * 3600), seconds: seconds, estimated: estimated)
        }
        let boundary = midnight.addingTimeInterval(3600)
        let task = SkydiveSnapshot.Entry(id: "task", created: boundary, lastActivity: boundary.addingTimeInterval(20))
        let earlier = SkydiveSnapshot.Entry(id: "earlier", created: midnight, lastActivity: boundary.addingTimeInterval(600))
        try store.saveSkydive(.init(hours: [hour(-1, seconds: 15), hour(0, seconds: 60), hour(1, seconds: 30, estimated: true)],
                                    tasks: [earlier, task], speed: "default"), device: "local", accountID: "a")
        try store.saveSkydive(.init(hours: [hour(1, seconds: 10)], tasks: [], speed: "default"), device: "remote", accountID: "b")
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO usage(source_line,rollout_id,thread_id,total_tokens,occurred_at,source,model)
                VALUES (1,'log','chat',100,?,'local','model')
                """, arguments: [midnight.timeIntervalSince1970 - 1])
        }
        let zone = "Asia/Shanghai"
        var query = UsageQuery(grouping: .thread, timezone: zone, limit: 1, sort: .amount)
        let page = try store.conversationPage(query)
        #expect(page.totalGroups == 4 && page.hasMore)
        let group = try #require(page.rows.first)
        #expect(group.thread?.title == "Skydive" && group.skydiveDay == "2026-12-24")
        #expect(group.thread?.lastActiveAt == earlier.lastActivity.timeIntervalSince1970)
        #expect(group.summary.skydiveSeconds == 90 && group.summary.skydiveEstimatedSeconds == 30)
        #expect(group.summary.records == 0 && group.summary.reportedTokens == nil)
        #expect(group.summary.knownAmountNanoUSD == 3_000_000_000)
        #expect(group.summary.apiKnownAmountNanoUSD == group.summary.knownAmountNanoUSD)
        let recent = try store.overviewReport(period: .all, now: midnight.addingTimeInterval(7200), timezone: zone)
        #expect(recent.conversationCount == 1 && recent.conversations.count == 4)
        #expect(recent.total?.records == 1 && recent.total?.totalTokens == 100)
        let chat = try #require(recent.conversations.first { $0.id == "chat" })
        var search = query
        search.filters.search = "local"
        #expect(try store.usageReport(search).rows.isEmpty)
        search.filters.search = "earlier"
        #expect(try store.conversationPage(search).rows.first?.summary.skydiveSeconds == 60)
        search.filters.search = "skydive"
        #expect(try store.usageReport(search).totalGroups == 3)

        // Inserting another hour and another request must not move an already open page.
        try store.saveSkydive(.init(hours: [hour(2, seconds: 90)], tasks: [], speed: "default"), device: "local", accountID: "a")
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO usage(source_line,rollout_id,thread_id,total_tokens,occurred_at,source,model)
                VALUES (2,'log','chat',200,?,'local','model')
                """, arguments: [midnight.timeIntervalSince1970 + 1])
        }
        var focused = group.focusedQuery(query)
        focused.limit = 100
        let details = try store.usageRecords(focused)
        let record = try #require(details.rows.first)
        #expect(details.rows.compactMap(\.skydiveSeconds) == [60, 30])
        #expect(details.rows.map { $0.skydiveTasks.map(\.id) } == [["earlier"], ["task"]])
        #expect(details.skydiveDaySummary?.skydiveEstimatedSeconds == 30)
        #expect(record.skydivePricePerMinute == 2 && record.apiKnownAmountNanoUSD == nil && record.apiAmountNanoUSD == nil)
        #expect(record.threadID == nil && record.responseID == nil && record.turnID == nil)
        try store.saveSkydive(.init(hours: [hour(1, seconds: 45)], tasks: [], speed: "default"), device: "local", accountID: "a")
        let refreshed = try #require(try store.usageRecords(focused).skydiveDaySummary)
        #expect(refreshed.skydiveSeconds == 105 && refreshed.skydiveEstimatedSeconds == 0)
        #expect(refreshed.knownAmountNanoUSD == 3_500_000_000 && refreshed.apiKnownAmountNanoUSD == refreshed.knownAmountNanoUSD)
        #expect(try store.usageRecords(chat.focusedQuery(query)).rows.map(\.totalTokens) == [100])
        query.timezone = "UTC"
        query.account = .account("a")
        query.filters.model = .value("Skydive")
        let utc = try store.conversationPage(query)
        #expect(utc.totalGroups == 1 && utc.rows.first?.skydiveDay == "2026-12-23")
        #expect(utc.rows.first?.summary.skydiveSeconds == 210)
    }
}
