import Foundation
import GRDB
import Testing
@testable import TokenTickCore

struct LimitQueryTests {
    private func snapshot(_ time: Double, reset: Int64, percent: Double, account: String? = "a", start: Double? = nil,
                          file: String? = nil) -> CurrentLimitSnapshot {
        var result = CurrentLimitSnapshot(accountID: account, observedAt: time, source: "local", scopeKey: account.map { "account:" + $0 } ?? "unknown",
            windows: [.init(limitID: "codex", kind: "secondary", usedPercent: percent, durationMinutes: 10080, resetsAt: reset)], sourceJSON: "{}",
            turnStartedAt: start ?? time)
        result.fileName = file
        return result
    }

    @Test func deadlinesAndFirstObservationsAllowIdleGaps() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.observeWeeklyLimits([snapshot(200,reset:1000,percent:70,start:150)])
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 999))
        #expect(try store.weeklyLimitHistory().rows.isEmpty)
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 1000))
        try store.observeWeeklyLimits([snapshot(5000,reset:9000,percent:2,start:4900)])
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 9000))
        let rows = try store.weeklyLimitHistory().rows.sorted { $0.startedAtInferred < $1.startedAtInferred }
        #expect(rows.count == 2)
        #expect(rows.first?.startedAtInferred == 200 && rows.first?.endsAt == 1000)
        #expect(rows.last?.startedAtInferred == 5000 && rows.last?.endsAt == 9000)
    }

    @Test func resetDriftAcrossRestartUpdatesOneCycle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("usage.sqlite")
        let store = try UsageStore(databaseURL: url)
        try store.observeWeeklyLimits([snapshot(300,reset:1000,percent:80,start:200)])
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 2000))
        let reopened = try UsageStore(databaseURL: url)
        try reopened.observeWeeklyLimits([snapshot(400,reset:1001,percent:95,start:250), snapshot(250,reset:1000,percent:30,start:100)])
        try reopened.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 2000))
        let rows = try reopened.weeklyLimitHistory().rows
        #expect(rows.count == 1)
        #expect(rows.first?.startedAtInferred == 250 && rows.first?.lastUsedPercent == 95)
        #expect(try reopened.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 2000)) == 0)
    }

    @Test func interleavedWindowsDoNotEndBeforeTheirDeadlines() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.observeWeeklyLimits([snapshot(200,reset:1000,percent:70),snapshot(300,reset:2000,percent:2),snapshot(400,reset:1001,percent:80)])
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 500))
        #expect(try store.weeklyLimitHistory().rows.isEmpty)
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 3000))
        let rows = try store.weeklyLimitHistory().rows.sorted { $0.endsAt < $1.endsAt }
        #expect(rows.count == 1)
        #expect(rows.first?.endsAt == 1001 && rows.first?.lastUsedPercent == 80)
    }

    @Test func confirmedEarlyResetAndBackwardConflictAreIndependent() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let values = [snapshot(200,reset:1000,percent:80,start:100),
            snapshot(300,reset:2000,percent:2,start:100),snapshot(400,reset:2000,percent:4,start:100),
            snapshot(500,reset:1500,percent:40,start:490)]
        try store.observeWeeklyLimits([values[0],values[1]])
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 600))
        #expect(try store.weeklyLimitHistory().rows.isEmpty)
        try store.observeWeeklyLimits([values[2],values[3]])
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 3000))
        let rows = try store.weeklyLimitHistory().rows.sorted { $0.endsAt < $1.endsAt }
        #expect(rows.count == 2)
        #expect(rows.first?.resetKind == "early" && rows.first?.endsAt == 300)
        #expect(rows.last?.startedAtInferred == 300 && rows.last?.endsAt == 2000)
        var reversed = WeeklyCycleCalculator()
        for value in values.reversed() { reversed.consume(value) }
        try store.pool.write { db in _ = try reversed.saveCompleted(db: db, now: 3000) }
        #expect(try store.weeklyLimitHistory().rows.sorted { $0.endsAt < $1.endsAt } == rows)
    }

    @Test func lateOldWindowDoesNotUndoConfirmedResetAfterRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        var evidence = WeeklyCycleCalculator()
        // File A contains an old-window response after file B has established a reset.
        for value in [snapshot(100,reset:1000,percent:0),snapshot(200,reset:1000,percent:80),snapshot(600,reset:1000,percent:1),
                      snapshot(300,reset:2000,percent:2),snapshot(500,reset:2000,percent:4)] {
            evidence.consume(value)
        }
        var state = RolloutParserState(); state.weeklyWindows = evidence.windows
        let json = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        try store.pool.write { db in
            try db.execute(sql: "INSERT INTO scan_files(rollout_id,thread_id,file_name,parser_state_json) VALUES ('a','a','a.jsonl',?)", arguments: [json])
        }
        let reopened = try UsageStore(databaseURL: store.databaseURL)
        try reopened.restoreWeeklyWindows()
        try reopened.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 3000))
        let rows = try reopened.weeklyLimitHistory().rows.sorted { $0.endsAt < $1.endsAt }
        #expect(rows.count == 2)
        #expect(rows.first?.endsAt == 300 && rows.first?.lastUsedPercent == 80)
        #expect(rows.last?.startedAtInferred == 300 && rows.last?.lastUsedPercent == 4)
        #expect(try reopened.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 3000)) == 0)
    }

    @Test func continuedOldCycleGrowthDisprovesEarlyResetAcrossRestart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        var evidence = WeeklyCycleCalculator()
        let initial = [snapshot(100,reset:1000,percent:6),
                       snapshot(200,reset:1500,percent:0),snapshot(300,reset:1500,percent:9)]
        for value in initial { evidence.consume(value) }
        try store.pool.write { _ = try evidence.saveCompleted(db: $0, now: 4000) }
        #expect(try store.weeklyLimitHistory().rows.count == 2)
        for value in [snapshot(400,reset:1000,percent:7),snapshot(600,reset:1500,percent:41),
                      snapshot(610,reset:1000,percent:10),snapshot(990,reset:1000,percent:100),
                      snapshot(1010,reset:2000,percent:0),snapshot(1100,reset:2000,percent:40),
                      snapshot(1200,reset:3000,percent:0),snapshot(1300,reset:3000,percent:2),
                      snapshot(1400,reset:2000,percent:42),snapshot(1500,reset:3000,percent:10)] {
            evidence.consume(value)
        }
        var state = RolloutParserState(); state.weeklyWindows = evidence.windows
        let json = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        try store.pool.write {
            try $0.execute(sql: "INSERT INTO scan_files(rollout_id,thread_id,file_name,parser_state_json) VALUES ('a','a','a.jsonl',?)", arguments: [json])
        }
        let reopened = try UsageStore(databaseURL: store.databaseURL)
        try reopened.restoreWeeklyWindows()
        try reopened.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 4000))
        let rows = try reopened.weeklyLimitHistory().rows.sorted { $0.startedAtInferred < $1.startedAtInferred }
        #expect(rows.count == 3)
        #expect(rows[0].endsAt == 1000 && rows[0].lastUsedPercent == 100 && rows[0].resetKind == "natural")
        #expect(rows[1].startedAtInferred == 1010 && rows[1].endsAt == 1200 && rows[1].resetKind == "early")
        #expect(rows[2].startedAtInferred == 1200 && rows[2].endsAt == 3000)
        #expect(try reopened.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 4000)) == 0)
    }

    @Test func zeroOnlyCandidateDoesNotBlockFollowingCycles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.observeWeeklyLimits([
            snapshot(100,reset:1000,percent:28),
            snapshot(200,reset:1500,percent:0),snapshot(210,reset:1500,percent:0),
            snapshot(300,reset:2000,percent:0),snapshot(310,reset:2000,percent:0),snapshot(400,reset:2000,percent:3),
            snapshot(500,reset:2500,percent:0),snapshot(510,reset:2500,percent:2)])
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 3000))
        let rows = try store.weeklyLimitHistory().rows.sorted { $0.startedAtInferred < $1.startedAtInferred }
        #expect(rows.count == 3)
        #expect(rows[0].endsAt == 300)
        #expect(rows[1].startedAtInferred == 300 && rows[1].endsAt == 500)
        #expect(rows[2].startedAtInferred == 500)
    }

    @Test func usedWindowReplacesIdleBoundaryAfterNaturalReset() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO usage(source_line,rollout_id,account_id,source,occurred_at,total_tokens) VALUES
                    (1,'a','a','local',500,25),
                    (2,'a','a','local',1080,20),
                    (3,'a','a','local',1150,50);
                """)
        }
        try store.observeWeeklyLimits([
            snapshot(100,reset:1000,percent:80),snapshot(1010,reset:2000,percent:0),
            snapshot(1100,reset:2250,percent:0)])
        #expect(store.currentWeeklyCycleStart(accountID: "a", resetsAt: 2000) == 1010)
        #expect(store.currentWeeklyCycleStart(accountID: "a", resetsAt: 2250) == nil)
        try store.observeWeeklyLimits([snapshot(1200,reset:2250,percent:8)])
        #expect(store.currentWeeklyCycleStart(accountID: "a", resetsAt: 2000) == nil)
        #expect(store.currentWeeklyCycleStart(accountID: "a", resetsAt: 2250) == 1100)
        let current = try #require(try store.currentWeeklyLimitUsage(accountID: "a", resetsAt: 2250))
        #expect(current.totalTokens == 50 && current.requestCount == 1)

        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 2250))
        let rows = try store.weeklyLimitHistory().rows.sorted { $0.endsAt < $1.endsAt }
        try #require(rows.count == 2)
        #expect(rows[0].startedAtInferred == 100 && rows[0].endsAt == 1000 && rows[0].resetKind == "natural")
        #expect(rows[1].startedAtInferred == 1100 && rows[1].endsAt == 2250 && rows[1].resetKind == "natural")
        #expect(rows[1].totalTokens == current.totalTokens && rows[1].requestCount == current.requestCount)
    }

    @Test func laterPositiveEvidenceKeepsAnInitiallyIdleWindow() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.observeWeeklyLimits([
            snapshot(1010,reset:2000,percent:0),snapshot(1100,reset:2250,percent:0),
            snapshot(1150,reset:2250,percent:8),snapshot(1200,reset:2000,percent:9)])
        #expect(store.currentWeeklyCycleStart(accountID: "a", resetsAt: 2000) == 1010)
        #expect(store.currentWeeklyCycleStart(accountID: "a", resetsAt: 2250) == nil)
    }

    @Test func cycleTotalsUseMessageTimesAndExcludeIdleGaps() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO usage(source_line,rollout_id,account_id,source,occurred_at,turn_key,turn_started_at,total_tokens,amount,input_amount) VALUES
                    (1,'a','a','local',200,'turn:x',200,10,100,100),
                    (2,'a','a','local',1200,'turn:x',200,20,NULL,50),
                    (3,'a','a','local',1500,NULL,1500,40,400,400),
                    (4,'a','a','local',2000,NULL,2000,50,500,500),
                    (5,'b','b','local',300,NULL,300,99,900,900);
                """)
        }
        try store.observeWeeklyLimits([snapshot(200,reset:1000,percent:70,start:200),snapshot(2000,reset:3000,percent:2,start:2000)])
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 4000))
        let rows = try store.weeklyLimitHistory().rows.sorted { $0.endsAt < $1.endsAt }
        #expect(rows.first?.totalTokens == 30 && rows.first?.requestCount == 2)
        #expect(rows.first?.amountNanoUSD == nil && rows.first?.knownAmountNanoUSD == 150)
        #expect(rows.last?.totalTokens == 50)
        try store.pool.write { try $0.execute(sql: "UPDATE usage SET amount=50 WHERE source_line=2") }
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 4000))
        #expect(try store.weeklyLimitHistory().rows.first { $0.endsAt == 1000 }?.amountNanoUSD == 150)
    }

    @Test func upgradeReplaysOldCheckpointsAndPreservesFacts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let thread = "00000000-0000-0000-0000-000000000099"
        let path = sessions.appendingPathComponent("rollout-2026-01-01T00-00-00-\(thread).jsonl")
        let log = """
        {"timestamp":"2026-01-01T00:00:00Z","type":"session_meta","payload":{"id":"\(thread)","creator_account_id":"a"}}
        {"timestamp":"2026-01-01T01:00:00Z","type":"turn_context","payload":{"turn_id":"turn-1"}}
        {"timestamp":"2026-01-01T01:00:10Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"output_tokens":0,"total_tokens":100},"last_token_usage":{"input_tokens":100,"output_tokens":0,"total_tokens":100}},"rate_limits":{"secondary":{"used_percent":40,"window_minutes":10080,"resets_at":1767834000}}}}

        """
        try Data(log.utf8).write(to: path)
        let url = root.appendingPathComponent("usage.sqlite")
        let legacy = try DatabaseQueue(path: url.path)
        try StoreSchema.migrator.migrate(legacy, upTo: "schema.5")
        var state = RolloutParserState(); state.version = 11; state.accountID = "a"
        var fileState = try FileSnapshot(url: path, compressed: false); fileState.completed = true
        let stateJSON = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        let fileJSON = String(decoding: try JSONEncoder().encode(fileState), as: UTF8.self)
        try await legacy.write { db in
            try db.execute(sql: "INSERT INTO scan_files(rollout_id,thread_id,file_name,current_path,parser_state_json,file_state_json) VALUES (?,?,?,?,?,?)",
                arguments: [thread,thread,path.lastPathComponent,path.path,stateJSON,fileJSON])
            try db.execute(sql: "INSERT INTO usage(source_line,rollout_id,source,occurred_at,total_tokens,amount) VALUES (1,'preserved','local',1,7,123)")
            try db.execute(sql: """
                INSERT INTO weekly_limit_cycles(id,limit_id,started_at,scheduled_reset_at,ended_at,reset_kind,last_observed_at)
                VALUES ('old','codex',0,1000,500,'early',400)
                """)
        }
        try legacy.close()
        let store = try UsageStore(databaseURL: url)
        #expect(try store.tableCounts()["usage"] == 1)
        #expect(try store.weeklyLimitHistory().rows.isEmpty)
        let first = try await LocalUsageScanner(store: store).scan(codexHome: root)
        #expect(first.issueCount == 0 && first.scannedFiles == 1)
        let rows = try store.weeklyLimitHistory().rows
        #expect(rows.count == 1 && rows.first?.startedAtInferred == 1767229210 && rows.first?.endsAt == 1767834000)
        let reopened = try UsageStore(databaseURL: url)
        let unchanged = try await LocalUsageScanner(store: reopened).scan(codexHome: root)
        #expect(unchanged.scannedFiles == 0 && unchanged.scannedBytes == 0)
        #expect(try reopened.weeklyLimitHistory().rows == rows)
        #expect(try await reopened.pool.read { try String.fetchOne($0, sql: "SELECT value FROM app_metadata WHERE key='weekly_cycles_rebuild'") } == "complete")
        #expect(try await reopened.pool.read { try Int.fetchOne($0, sql: "SELECT amount FROM usage WHERE rollout_id='preserved'") } == 123)
    }

    @Test func excludedAndNonWeeklyWindowsDoNotCreateCycles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        var inherited = snapshot(200,reset:1000,percent:80); inherited.historyExclusion = "inherited"
        let short = CurrentLimitSnapshot(accountID: "a", observedAt: 200, source: "local", scopeKey: "account:a",
            windows: [.init(limitID: "codex",kind:"primary",usedPercent:20,durationMinutes:300,resetsAt:18200)], sourceJSON:"{}")
        try store.observeWeeklyLimits([inherited,short])
        try store.saveCompletedWeeklyCycles()
        #expect(try store.weeklyLimitHistory().rows.isEmpty)
    }

    @Test func currentCycleTotalsAgreeWithHistoryWithoutPersistingActiveCycle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO usage(source_line,rollout_id,account_id,source,occurred_at,turn_key,turn_started_at,total_tokens,amount,input_amount) VALUES
                    (1,'a','a','local',210,'turn:x',200,10,100,100),
                    (2,'a','a','local',1200,'turn:x',200,20,NULL,50),
                    (3,'a','a','local',500,'turn:old',100,40,400,400),
                    (4,'a','a','local',1000,NULL,NULL,50,500,500),
                    (5,'b','b','local',300,NULL,NULL,99,900,900),
                    (6,'unknown',NULL,'local',300,NULL,NULL,99,900,900),
                    (7,'a','a','local',999,NULL,NULL,5,NULL,NULL);
                """)
        }
        try store.observeWeeklyLimits([snapshot(200,reset:1000,percent:70,start:100)])
        let current = try #require(try store.currentWeeklyLimitUsage(accountID: "a", resetsAt: 1000))
        #expect(current.startedAtInferred == 200)
        #expect(current.totalTokens == 35 && current.requestCount == 3)
        #expect(current.amountNanoUSD == nil && current.knownAmountNanoUSD == 150)
        var query = UsageQuery(grouping: .total, timezone: "UTC", account: .account("a"))
        query.filters.usesCycleTurnDates = true
        query.filters.occurredFrom = try #require(store.currentWeeklyCycleStart(accountID: "a", resetsAt: 1000))
        query.filters.occurredBefore = 1000
        let overview = try store.overviewReport(period: .week, query: query)
        #expect(overview.total == (try store.usageReport(query)).rows.first)
        #expect(overview.total?.totalTokens == current.totalTokens)
        #expect(overview.total?.knownAmountNanoUSD == current.knownAmountNanoUSD)
        #expect(overview.trend.reduce(0) { $0 + $1.summary.totalTokens } == current.totalTokens)
        #expect(try store.usageRecords(query).rows.count == current.requestCount)
        #expect(try store.weeklyLimitHistory().rows.isEmpty)
        #expect(try store.currentWeeklyLimitUsage(accountID: "b", resetsAt: 1000) == nil)
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 1000))
        let ended = try #require(try store.weeklyLimitHistory().rows.first)
        #expect(ended.totalTokens == current.totalTokens && ended.requestCount == current.requestCount)
        #expect(ended.amountNanoUSD == current.amountNanoUSD && ended.knownAmountNanoUSD == current.knownAmountNanoUSD)
    }

    @Test func localOnlyCycleDetailsSkipCloudRecords() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let anchor = try #require(ISO8601DateFormatter().date(from: "2026-12-01T04:00:00Z"))
        let time = anchor.timeIntervalSince1970
        let reset = Int64(time) + 3600
        try store.observeWeeklyLimits([snapshot(time - 3600, reset: reset, percent: 20)])
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO cloud_usage(account_id, utc_date, models_json)
                VALUES ('a', '2026-12-01', ?)
                """, arguments: [#"[{"clientID":"CODEX_WORK_WEB","tokens":42,"amountNanoUSD":50,"inferredFromLocalClient":false}]"#])
        }
        let current = try #require(try store.currentWeeklyCycleUsage(accountID: "a", resetsAt: reset))
        #expect(current.cloud?.reportedTokens == 42)
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: Double(reset)))
        let ended = try #require(try store.weeklyLimitHistory().rows.first)
        #expect(try store.weeklyCycleCloudUsage(accountID: "a", from: ended.startedAtInferred, before: ended.endsAt)?.reportedTokens == 42)

        try store.pool.write { try $0.execute(sql: "UPDATE cloud_usage SET models_json = 'invalid'") }
        #expect(try store.weeklyLimitHistory().rows == [ended])

        // The ended cycle is still available in memory under the same reset boundary.
        let localCurrent = try #require(try store.currentWeeklyCycleUsage(accountID: "a", resetsAt: reset, includeCloud: false))
        #expect(localCurrent.local == current.local && localCurrent.cloud == nil)
        #expect(try store.currentWeeklyLimitUsage(accountID: "a", resetsAt: reset) == current.local)
    }

    @Test func historicalCloudUsageFollowsCorrectedCycleStart() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let anchor = try #require(ISO8601DateFormatter().date(from: "2026-12-01T04:00:00Z"))
        let time = anchor.timeIntervalSince1970
        let reset = Int64(time) + 3600
        let end = Date(timeIntervalSince1970: Double(reset))
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO cloud_usage(account_id, utc_date, models_json)
                VALUES ('a', '2026-12-01', ?)
                """, arguments: [#"[{"clientID":"CODEX_WORK_WEB","tokens":42,"amountNanoUSD":50,"inferredFromLocalClient":false}]"#])
        }
        try store.observeWeeklyLimits([snapshot(time + 0.5, reset: reset, percent: 20)])
        try store.saveCompletedWeeklyCycles(now: end)
        let initial = try #require(try store.weeklyLimitHistory().rows.first)
        #expect(initial.startedAtInferred == time + 0.5)
        #expect(try store.weeklyCycleCloudUsage(accountID: "a", from: initial.startedAtInferred, before: initial.endsAt) == nil)

        try store.observeWeeklyLimits([snapshot(time - 0.5, reset: reset, percent: 10)])
        try store.saveCompletedWeeklyCycles(now: end)
        let corrected = try #require(try store.weeklyLimitHistory().rows.first)
        #expect(corrected.id == initial.id && corrected.startedAtInferred == time - 0.5)
        #expect(try store.weeklyCycleCloudUsage(accountID: "a", from: corrected.startedAtInferred, before: corrected.endsAt)?.reportedTokens == 42)
    }

    @Test func currentCycleRequiresAcceptedBoundaryAndRecognizesConfirmedEarlyReset() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        #expect(try store.currentWeeklyLimitUsage(accountID: "a", resetsAt: 1000) == nil)
        try store.observeWeeklyLimits([snapshot(200,reset:1000,percent:80),snapshot(300,reset:2000,percent:2)])
        #expect(try store.currentWeeklyLimitUsage(accountID: "a", resetsAt: 2000) == nil)
        try store.observeWeeklyLimits([snapshot(400,reset:2000,percent:4)])
        let current = try #require(try store.currentWeeklyLimitUsage(accountID: "a", resetsAt: 2001))
        #expect(current.startedAtInferred == 300 && current.scheduledResetAt == 2001)
        #expect(current.totalTokens == 0 && current.requestCount == 0)
        #expect(try store.currentWeeklyLimitUsage(accountID: "a", resetsAt: 1000) == nil)
        #expect(try store.currentWeeklyLimitUsage(accountID: "a", resetsAt: 2061) == nil)
        #expect(try store.weeklyLimitHistory().rows.isEmpty)
    }

    @Test func liveResetAndZeroUsageLogAllowAProvisionalCycleUntilConfirmation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.observeWeeklyLimits([snapshot(100, reset: 1000, percent: 80),
                                       snapshot(300, reset: 2000, percent: 0)])
        #expect(store.currentWeeklyCycle(accountID: "a", resetsAt: 2000, apiConfirmedReset: 2000, now: 310) == nil)

        try store.observeWeeklyLimits([snapshot(320, reset: 2005, percent: 0, file: "new.jsonl")])
        #expect(store.currentWeeklyCycle(accountID: "a", resetsAt: 2000, apiConfirmedReset: 2000, now: 250) == nil)
        #expect(store.currentWeeklyCycle(accountID: "a", resetsAt: 2000, apiConfirmedReset: 2000, now: 310) == nil)
        #expect(store.currentWeeklyCycle(accountID: "a", resetsAt: 2000, now: 350) == nil)
        #expect(store.currentWeeklyCycle(accountID: "b", resetsAt: 2000, apiConfirmedReset: 2000, now: 350) == nil)
        #expect(store.currentWeeklyCycle(accountID: "a", resetsAt: 2010, apiConfirmedReset: 2061, now: 350) == nil)
        #expect(store.currentWeeklyCycle(accountID: "a", resetsAt: 2000, apiConfirmedReset: 2000, now: 1000) == nil)
        #expect(store.currentWeeklyCycle(accountID: "a", resetsAt: 2000, apiConfirmedReset: 2000, now: 2000) == nil)

        let provisional = try #require(store.currentWeeklyCycle(accountID: "a", resetsAt: 2010, apiConfirmedReset: 2000, now: 350))
        #expect(provisional.isProvisional && provisional.provisionalUntil == 1000)
        #expect(provisional.startedAt == 300 && provisional.resetsAt == 2010)
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO usage(source_line,rollout_id,account_id,source,occurred_at,total_tokens) VALUES
                    (1,'a','a','local',299,11),
                    (2,'a','a','local',300,20),
                    (3,'a','a','local',2010,30),
                    (4,'b','b','local',350,40)
                """)
        }
        let usage = try store.currentWeeklyCycleUsage(provisional, includeCloud: false).local
        #expect(usage.totalTokens == 20 && usage.requestCount == 1)
        #expect(usage.lastObservedAt == 320 && usage.lastUsedPercent == 0)
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 350))
        #expect(try store.weeklyLimitHistory().rows.isEmpty)

        try store.observeWeeklyLimits([snapshot(400, reset: 2000, percent: 1, file: "new.jsonl")])
        let confirmed = try #require(store.currentWeeklyCycle(accountID: "a", resetsAt: 2010, now: 400))
        #expect(!confirmed.isProvisional && confirmed.startedAt == provisional.startedAt)
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 400))
        let previous = try #require(try store.weeklyLimitHistory().rows.first)
        #expect(previous.endsAt == provisional.startedAt && previous.resetKind == "early")
        #expect(previous.totalTokens == 11)
    }

    @Test func provisionalLogMustMatchTheLatestAPIDeadlineDirectly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.observeWeeklyLimits([snapshot(100, reset: 1000, percent: 80),
                                       snapshot(300, reset: 2000, percent: 0),
                                       snapshot(320, reset: 2060, percent: 0, file: "new.jsonl")])
        #expect(store.currentWeeklyCycle(accountID: "a", resetsAt: 2000, apiConfirmedReset: 2000, now: 350)?.isProvisional == true)
        try store.observeWeeklyLimits([snapshot(360, reset: 1940, percent: 0)])
        #expect(store.currentWeeklyCycle(accountID: "a", resetsAt: 1940, apiConfirmedReset: 1940, now: 360) == nil)
    }

    @Test func continuedOldWindowDisprovesTheProvisionalCycleAndKeepsTheNaturalReset() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.observeWeeklyLimits([snapshot(100, reset: 1000, percent: 80),
                                       snapshot(300, reset: 2000, percent: 0, file: "candidate.jsonl"),
                                       snapshot(320, reset: 2000, percent: 0, file: "candidate.jsonl")])
        #expect(store.currentWeeklyCycle(accountID: "a", resetsAt: 2000, apiConfirmedReset: 2000, now: 340)?.isProvisional == true)

        try store.observeWeeklyLimits([snapshot(360, reset: 1000, percent: 90, file: "old.jsonl")])
        #expect(store.currentWeeklyCycle(accountID: "a", resetsAt: 2000, apiConfirmedReset: 2000, now: 360) == nil)
        try store.observeWeeklyLimits([snapshot(350, reset: 2000, percent: 1, file: "candidate.jsonl")])
        #expect(store.currentWeeklyCycle(accountID: "a", resetsAt: 2000, apiConfirmedReset: 2000, now: 360) == nil)

        try store.observeWeeklyLimits([snapshot(1050, reset: 3000, percent: 0)])
        let current = try #require(store.currentWeeklyCycle(accountID: "a", resetsAt: 3000, now: 1050))
        #expect(!current.isProvisional && current.startedAt == 1050)
        try store.saveCompletedWeeklyCycles(now: Date(timeIntervalSince1970: 1050))
        let previous = try #require(try store.weeklyLimitHistory().rows.first)
        #expect(previous.endsAt == 1000 && previous.resetKind == "natural" && previous.lastUsedPercent == 90)
    }

    @Test func currentCycleUsesRestoredEvidenceAndLeavesUnknownPricesUnknown() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        var evidence = WeeklyCycleCalculator()
        evidence.consume(snapshot(200,reset:1000,percent:20))
        var state = RolloutParserState(); state.weeklyWindows = evidence.windows
        let json = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        try store.pool.write { db in
            try db.execute(sql: "INSERT INTO scan_files(rollout_id,thread_id,file_name,parser_state_json) VALUES ('a','a','a.jsonl',?)", arguments: [json])
            try db.execute(sql: "INSERT INTO usage(source_line,rollout_id,account_id,source,occurred_at,total_tokens) VALUES (1,'a','a','local',300,7)")
        }
        let reopened = try UsageStore(databaseURL: store.databaseURL)
        try reopened.restoreWeeklyWindows()
        let current = try #require(try reopened.currentWeeklyLimitUsage(accountID: "a", resetsAt: 1000))
        #expect(current.startedAtInferred == 200 && current.totalTokens == 7)
        #expect(current.amountNanoUSD == nil && current.knownAmountNanoUSD == nil)
        #expect(try reopened.weeklyLimitHistory().rows.isEmpty)
    }

    @Test func cancelledCurrentCycleQueryDoesNotWriteHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.observeWeeklyLimits([snapshot(200,reset:1000,percent:20)])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try store.currentWeeklyLimitUsage(accountID: "a", resetsAt: 1000)
        }
        do {
            _ = try await task.value
            Issue.record("Expected cancellation")
        } catch is CancellationError {}
        #expect(try store.weeklyLimitHistory().rows.isEmpty)
    }
}
