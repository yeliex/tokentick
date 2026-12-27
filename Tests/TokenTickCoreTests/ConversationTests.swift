import Foundation
import GRDB
import Testing
@testable import TokenTickCore

struct ConversationTests {
    @Test func recentActivityAndPaginationRankWholeConversations() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO threads(thread_id,title) VALUES ('root','Conversation');
                WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<10)
                INSERT INTO threads(thread_id,parent_thread_id,agent_nickname) SELECT 'agent'||x,'root','Alex' FROM n;
                WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<100)
                INSERT INTO threads(thread_id,title) SELECT 't'||x,'Task '||x FROM n;
                INSERT INTO usage(source_line,rollout_id,thread_id,occurred_at,total_tokens,source)
                SELECT 1,thread_id,thread_id,? - CASE
                    WHEN thread_id='root' THEN 200 WHEN parent_thread_id IS NOT NULL THEN CAST(substr(thread_id,6) AS INTEGER)
                    ELSE 10 + CAST(substr(thread_id,2) AS INTEGER) END,
                    CASE WHEN thread_id='root' THEN 1 WHEN parent_thread_id IS NOT NULL THEN 10
                    ELSE CAST(substr(thread_id,2) AS INTEGER) END,'local' FROM threads;
                """, arguments: [now.timeIntervalSince1970])
        }
        let report = try store.overviewReport(period: .week, now: now, timezone: "UTC")
        #expect(report.conversations.count == 10)
        #expect(report.conversationCount == 101)
        var agentsOnly = report.query
        agentsOnly.filters.occurredFrom = now.timeIntervalSince1970 - 10
        let agents = try store.overviewReport(period: .week, query: agentsOnly)
        #expect(agents.total?.records == 10)
        #expect(agents.conversationCount == 0)
        #expect(report.conversations.first?.id == "root")
        #expect(report.conversations.last?.id == "t9")
        let recent = try #require(report.conversations.first)
        #expect(recent.children.count == 10)
        #expect(recent.summary.totalTokens == 101)
        #expect(recent.thread?.lastActiveAt == now.timeIntervalSince1970 - 1)
        #expect(recent.ownThread?.lastActiveAt == now.timeIntervalSince1970 - 200)
        #expect(try store.usageRecords(recent.focusedQuery(report.query)).rows.count == 11)
        #expect(try store.usageRecords(recent.focusedQuery(report.query, ownOnly: true)).rows.map(\.totalTokens) == [1])

        _ = try store.rebuildStatistics(timezone: "UTC")
        var query = UsageQuery(grouping: .thread, timezone: "UTC", limit: 100)
        let first = try store.conversationPage(query)
        #expect(first.totalGroups == 101 && first.rows.count == 100 && first.hasMore)
        #expect(first.rows.first?.summary == recent.summary)
        #expect(first.rows.last?.id == "t2")
        query.offset = 100
        let last = try store.conversationPage(query)
        #expect(last.rows.map(\.id) == ["t1"] && !last.hasMore)
        #expect(try store.usageReport(query).totalGroups == 111)
    }

    @Test func recentConversationUsesTheDeviceOfTheDisplayedThread() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO threads(device,thread_id,title,parent_thread_id) VALUES
                    ('local','root','Local title',NULL), ('remote','root','Remote title',NULL),
                    ('remote','agent',NULL,'root');
                INSERT INTO usage(device,source_line,rollout_id,thread_id,occurred_at,total_tokens,source) VALUES
                    ('local',1,'root','root',100,1,'local'), ('remote',1,'agent','agent',200,2,'local');
                """)
        }
        let report = try store.overviewReport(period: .all, now: Date(timeIntervalSince1970: 300), timezone: "UTC")
        let row = try #require(report.conversations.first)
        #expect(row.thread?.title == "Remote title" && row.thread?.device == "remote")
        #expect(row.ownThread?.title == "Local title" && row.ownThread?.device == "local")
        #expect(row.children.first?.thread?.device == "remote")
    }

    @Test func filteredGrandchildKeepsItsPathAndOnlyMatchingRecords() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO threads(thread_id,title,parent_thread_id,agent_nickname) VALUES
                    ('main','Review',NULL,NULL), ('branch',NULL,'main','Alex'),
                    ('leaf',NULL,'branch','Nova'), ('other',NULL,'main','Sam');
                INSERT INTO usage(source_line,rollout_id,thread_id,usage_date,model,total_tokens,input_amount,api_input_amount,source) VALUES
                    (1,'main','main','2026-09-02','a',1,1,1,'local'),
                    (1,'branch','branch','2026-09-02','a',2,2,2,'local'),
                    (1,'leaf','leaf','2026-09-02','b',4,12,16,'local'),
                    (2,'leaf','leaf','2026-09-02','a',8,8,8,'local'),
                    (3,'leaf','leaf','2026-09-01','b',16,16,16,'local'),
                    (1,'other','other','2026-09-02','a',32,32,32,'local');
                """)
        }
        var query = UsageQuery(grouping: .thread, timezone: "UTC", fromDate: "2026-09-02")
        let all = try #require(store.conversationPage(query).rows.first)
        let branch = try #require(all.children.first { $0.id == "branch" })
        #expect(branch.summary.totalTokens == 14 && branch.own?.totalTokens == 2)
        #expect(try store.usageRecords(branch.focusedQuery(query)).rows.count == 3)
        query.filters.model = .value("b")
        let filtered = try #require(store.conversationPage(query).rows.first)
        #expect(filtered.id == "main" && filtered.own == nil)
        #expect(filtered.agentCount == 1 && filtered.totalAgentCount == 3 && filtered.autoExpand)
        #expect(filtered.children.map(\.id) == ["branch"])
        #expect(filtered.children.first?.own == nil)
        #expect(filtered.children.first?.children.first?.id == "leaf")
        #expect(filtered.summary.totalTokens == 4 && filtered.summary.records == 1)
        #expect(filtered.summary.knownAmountNanoUSD == 12 && filtered.summary.apiKnownAmountNanoUSD == 16)
        var focused = filtered.focusedQuery(query)
        #expect(try store.usageRecords(focused).rows.map(\.totalTokens) == [4])
        focused.grouping = .model
        #expect(try store.usageReport(focused).rows.map(\.totalTokens) == [4])
        query.filters.model = .all
        query.filters.search = "nova"
        #expect(try store.conversationPage(query).rows.first?.summary.totalTokens == 12)
        query.filters.search = "Review"
        #expect(try store.conversationPage(query).rows.first?.summary == all.summary)
        query.filters.search = "main"
        let main = try #require(store.conversationPage(query).rows.first)
        #expect(main.agentCount == 0 && main.totalAgentCount == 3)
        #expect(main.children.isEmpty && main.summary.totalTokens == 1)
        #expect(try store.usageRecords(main.focusedQuery(query)).rows.map(\.threadID) == ["main"])
    }

    @Test func openConversationKeepsItsRequestPagesAcrossNewInserts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try UsageStore(databaseURL: directory.appendingPathComponent("usage.sqlite"))
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO threads(thread_id,title,parent_thread_id) VALUES ('root','Review',NULL), ('agent',NULL,'root');
                INSERT INTO usage(source_line,rollout_id,thread_id,occurred_at,total_tokens,account_id,source) VALUES
                    (1,'root','root',100,1,'a','local'), (1,'agent','agent',200,2,'a','local'),
                    (2,'root','root',300,4,'b','local'), (3,'root','root',90000,8,'a','local');
                """)
        }
        _ = try store.rebuildStatistics(timezone: "UTC")
        let query = UsageQuery(grouping: .thread, timezone: "UTC", throughDate: "1970-01-01", account: .account("a"), limit: 1)
        let row = try #require(store.conversationPage(query).rows.first)
        #expect(row.ownThread?.lastActiveAt == 100 && row.thread?.lastActiveAt == 200)
        var focused = row.focusedQuery(query)
        #expect(try store.usageRecords(focused).rows.map(\.totalTokens) == [2])
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO usage(source_line,rollout_id,thread_id,occurred_at,total_tokens,account_id,source)
                VALUES (2,'agent','agent',250,16,'a','local')
                """)
        }
        focused.offset = 1
        #expect(try store.usageRecords(focused).rows.map(\.totalTokens) == [1])
        focused.grouping = .model; focused.offset = 0
        #expect(try store.usageReport(focused).rows.first?.totalTokens == 3)
        #expect(try store.conversationPage(query).rows.first?.summary.totalTokens == 19)
    }

    @Test func sameThreadIDOnDifferentDevicesFollowsItsOwnParentWithoutDroppingOrphans() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO threads(device,thread_id,parent_thread_id) VALUES
                    ('local','a',NULL),('remote','b',NULL),('local','agent','a'),('remote','agent','b'),
                    ('local','orphan','absent');
                INSERT INTO usage(device,source_line,rollout_id,thread_id,usage_date,total_tokens,source) VALUES
                    ('local',1,'l','agent','2026-09-02',10,'local'),
                    ('remote',1,'r','agent','2026-09-02',20,'local'),
                    ('local',1,'o','orphan','2026-09-02',30,'local');
                """)
        }
        let query = UsageQuery(grouping: .thread, timezone: "UTC")
        let page = try store.conversationPage(query)
        #expect(page.totalGroups == 3)
        #expect(page.rows.reduce(0) { $0 + $1.summary.totalTokens } == 60)
        for (id, device) in [("a", "local"), ("b", "remote")] {
            let conversation = try #require(page.rows.first { $0.id == id })
            #expect(try store.usageRecords(conversation.focusedQuery(query)).rows.map(\.device) == [device])
        }
    }
}
