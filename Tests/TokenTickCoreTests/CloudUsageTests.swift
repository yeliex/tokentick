import Foundation
import GRDB
import Synchronization
import Testing
@testable import TokenTickCore

struct CloudUsageTests {
    @Test func launchAndFixedBeijingChecksShareOneAttemptPerAccountAndSlot() throws {
        let dates = Date.ISO8601FormatStyle()
        let morning = try dates.parse("2026-12-10T02:00:00Z")
        let afternoon = try dates.parse("2026-12-10T06:00:00Z")
        let evening = try dates.parse("2026-12-10T14:00:00Z")
        let tomorrow = try dates.parse("2026-12-11T06:00:00Z")
        #expect(CloudUsageSchedule.nextCheck(after: morning) == afternoon)
        #expect(CloudUsageSchedule.nextCheck(after: afternoon) == evening)
        #expect(CloudUsageSchedule.nextCheck(after: evening) == tomorrow)

        var schedule = CloudUsageSchedule()
        let launch = schedule.beginIfDue(accountID: "a", now: morning)
        let tooSoon = schedule.beginIfDue(accountID: "a", now: afternoon)
        let firstLogin = schedule.beginIfDue(accountID: "b", now: afternoon.addingTimeInterval(36))
        let repeated = schedule.beginIfDue(accountID: "b", now: afternoon.addingTimeInterval(41))
        let eightHours = schedule.beginIfDue(accountID: "b", now: evening)
        let eveningSync = schedule.beginIfDue(accountID: "a", now: evening)
        #expect(launch && !tooSoon && firstLogin && !repeated && eightHours && eveningSync)
        // Waking after a missed slot does not replay a request. A relaunch gets its own first attempt.
        let wake = tomorrow.addingTimeInterval(600)
        let late = schedule.beginIfDue(accountID: "a", now: wake)
        schedule = CloudUsageSchedule()
        let relaunched = schedule.beginIfDue(accountID: "a", now: wake)
        #expect(!late && relaunched)
    }

    @Test func combinesMatchingNamesAndExcludesOverlappingDesktopAttribution() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        #expect(try store.cloudUsageDays(accountID: nil).isEmpty)
        let reports = try reportsForDay()
        let first = try #require(reports.first)
        #expect(first.accountingTime == Date(timeIntervalSince1970: 1_796_097_600))
        let loadedAt = Date()
        #expect(try store.saveCloudUsage(accountID: "sample-account", days: reports, fetchedAt: loadedAt, through: first.date))
        #expect(try !store.saveCloudUsage(accountID: "sample-account", days: reports, fetchedAt: loadedAt.addingTimeInterval(1), through: first.date))
        #expect(try store.cloudUsageDays(accountID: "sample-account").count == 1)
        #expect(try store.cloudUsageDays(accountID: "another").isEmpty)
        let query = UsageQuery(grouping: .total, timezone: "UTC", account: .account("sample-account"))
        let initial = try store.overviewReport(period: .all, query: query, sections: .all, source: .combined)
        #expect(initial.total?.knownAmountNanoUSD == 120_000_000)

        // A historical local import changes overlap without another cloud request.
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO usage(device,account_id,source_line,rollout_id,model,total_tokens,usage_date,source,amount,input_amount,api_amount,api_input_amount)
                VALUES ('local','sample-account',1,'sample','gpt-6.2-sol',100,'2026-12-01','local',1000,1000,2000,2000)
                """)
        }
        _ = try store.rebuildStatistics(timezone: "UTC")
        let combined = try store.overviewReport(period: .all, query: query, sections: .all, source: .combined)
        #expect(combined.models.map(\.group) == ["gpt-6.2-sol"])
        #expect(combined.total?.totalTokens == 150)
        #expect(combined.total?.knownAmountNanoUSD == 80_001_000)
        #expect(combined.total?.apiKnownAmountNanoUSD == 80_002_000)
        #expect(combined.models.first?.apiKnownAmountNanoUSD == 80_002_000)
        let cloud = try store.overviewReport(period: .all, query: query, sections: .all, source: .cloud)
        #expect(cloud.models.map(\.group) == ["gpt-6.2-sol"])
        #expect(cloud.total?.totalTokens == 50)
        #expect(cloud.total?.knownAmountNanoUSD == 120_000_000)
        #expect(cloud.total?.records == 0)
    }

    @Test func replacesChangedCountsAndPreservesClientsMissingFromTheResponse() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let reports = try reportsForDay()
        let now = Date()
        try store.saveCloudUsage(accountID: "sample-account", days: reports, fetchedAt: now, through: "2026-12-01")
        let later = now.addingTimeInterval(1)
        let partial = try CloudUsageDay.decodeReports(accountID: "sample-account", activity: Data("""
            {"balance_unit":"credit","data":[{"date":"2026-12-01","clients":[
              {"client_id":"CODEX_WORK_WEB","credits":3,"uncached_text_input_tokens":12,
               "cached_text_input_tokens":40,"text_output_tokens":8,"text_total_tokens":60}
            ]},{"date":"2026-12-02","clients":[]}]}
            """.utf8), attribution: Data(#"{"data":[]}"#.utf8))
        #expect(partial.map(\.date) == ["2026-12-01"])
        try store.saveCloudUsage(accountID: "sample-account", days: partial, fetchedAt: later, through: "2026-12-02")
        let stored = try store.cloudUsageDays(accountID: "sample-account")
        #expect(stored.map(\.date) == ["2026-12-01"])
        let web = try #require(stored.first).models.filter { $0.clientID == "CODEX_WORK_WEB" }
        #expect(web.compactMap(\.tokens) == [60])
        #expect(web.compactMap(\.input) == [52])
        #expect(web.compactMap(\.credits) == [3])
        #expect(web.compactMap(\.amountNanoUSD).isEmpty)
        #expect(stored.first?.models.filter(\.inferredFromLocalClient).compactMap(\.amountNanoUSD) == [40_000_000])
        #expect(try store.cloudUsageSyncPosition(accountID: "sample-account") ==
            CloudUsageSyncPosition(fetchedAt: later, through: "2026-12-02"))
    }

    @Test func clearsPriorAmountsWhenDesktopAttributionDisappearsOrWebUsageIsZero() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let accountID = "sample-account"
        let now = Date()
        try store.saveCloudUsage(accountID: accountID, days: reportsForDay(), fetchedAt: now)

        let changedDesktop = try CloudUsageDay.decodeReports(accountID: accountID, activity: Data("""
            {"balance_unit":"credit","data":[{"date":"2026-12-01","clients":[{"client_id":"CODEX_DESKTOP_APP","credits":3}]}]}
            """.utf8), attribution: Data(#"{"data":[]}"#.utf8))
        #expect(try store.saveCloudUsage(accountID: accountID, days: changedDesktop, fetchedAt: now.addingTimeInterval(1)))
        let day = try #require(store.cloudUsageDays(accountID: accountID).first)
        #expect(day.models.map(\.clientID) == ["CODEX_WORK_WEB"])
        #expect(day.models.compactMap(\.amountNanoUSD) == [80_000_000])

        let zeroWeb = try CloudUsageDay.decodeReports(accountID: accountID, activity: Data("""
            {"balance_unit":"credit","data":[{"date":"2026-12-01","clients":[{"client_id":"CODEX_WORK_WEB","credits":0,"text_total_tokens":0}]}]}
            """.utf8), attribution: Data(#"{"data":[]}"#.utf8))
        #expect(try store.saveCloudUsage(accountID: accountID, days: zeroWeb, fetchedAt: now.addingTimeInterval(2)))
        #expect(try store.cloudUsageDays(accountID: accountID).isEmpty)
        #expect(try !store.saveCloudUsage(accountID: accountID, days: zeroWeb, fetchedAt: now.addingTimeInterval(3)))
    }

    @Test func newlyReportedSpeedsDoNotInvalidateUpdatedClientCredits() throws {
        let first = try #require(reportsForDay().first)
        let updated = try #require(reportsForDay(credits: 10, speed: "future_speed").first)
        let merged = updated.retainingKnownAmounts(from: first)
        let web = try #require(merged.models.first { $0.clientID == "CODEX_WORK_WEB" })
        #expect(web.credits == 10)
        #expect(web.amountNanoUSD == 400_000_000)
    }

    @Test func keepsKnownAttributionWhenAnIdenticalReportLacksTheModel() throws {
        let first = try #require(reportsForDay().first)
        let partial = try #require(CloudUsageDay.decodeReports(accountID: "sample-account", activity: Data("""
            {"balance_unit":"credit","data":[{"date":"2026-12-01","clients":[
              {"client_id":"CODEX_WORK_WEB","credits":2,"uncached_text_input_tokens":10,
               "cached_text_input_tokens":35,"text_output_tokens":5,"text_total_tokens":50}
            ]}]}
            """.utf8), attribution: Data(#"{"data":[]}"#.utf8)).first)
        #expect(partial.retainingKnownAmounts(from: first) == first)
    }

    @Test func keepsActualTokenComponentsWhenSeveralModelsShareAClient() throws {
        let reports = try reportsForDay(extraAttribution: "," + #"{"surface":"work_web","model":"gpt-6.2-astra","thread_source":"user","value":2}"#)
        let rows = try #require(reports.first).models.filter { $0.clientID == "CODEX_WORK_WEB" }
        #expect(rows.compactMap(\.tokens) == [50])
        #expect(rows.compactMap(\.input) == [45])
        #expect(rows.compactMap(\.cached) == [35])
        #expect(rows.compactMap(\.output) == [5])
        #expect(rows.compactMap(\.amountNanoUSD).sorted() == [26_666_667, 53_333_333])
    }

    @Test func requestsAtMostThirtyDaysAndRevisitsThePreviousTwo() throws {
        let dates = Date.ISO8601FormatStyle()
        let now = try dates.parse("2026-12-10T12:00:00Z")
        #expect(CloudUsageClient.requestRange(now: now, previous: nil) == "2026-11-11"..."2026-12-10")
        let recent = CloudUsageSyncPosition(fetchedAt: now, through: "2026-12-04")
        #expect(CloudUsageClient.requestRange(now: now, previous: recent) == "2026-12-02"..."2026-12-10")
        let old = CloudUsageSyncPosition(fetchedAt: now, through: "2026-01-01")
        #expect(CloudUsageClient.requestRange(now: now, previous: old) == "2025-12-30"..."2026-01-28")
    }

    @Test func requestsUsageWithTheConfirmedAccountAndStopsAtMissingActivityOrUnauthorizedResponses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let codex = root.appendingPathComponent("codex")
        try Data("""
            #!/bin/sh
            [ "$1" = app-server ] && [ "$2" = --stdio ] || exit 1
            while IFS= read -r line; do
              case "$line" in
                *'"method":"initialize"'*) printf '%s\\n' '{"id":1,"result":{}}' ;;
                *'"method":"getAuthStatus"'*)
                  if [ -f "$CODEX_HOME/fail-auth" ]; then
                    printf '%s\\n' '{"id":2,"error":{"code":-32001,"message":"private server response"}}'
                    continue
                  fi
                  printf '%s\\n' "$line" >> "$CODEX_HOME/auth-requests"
                  id=2
                  case "$line" in *'"id":3'*) id=3 ;; esac
                  printf '{"id":%s,"result":{"authMethod":"chatgpt","authToken":"\(StubUsageEndpoint.token)"}}\\n' "$id"
                  ;;
              esac
            done
            """.utf8).write(to: codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codex.path)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubUsageEndpoint.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let dates = "2026-12-01"..."2026-12-01"
        let batch = try await CloudUsageClient.fetch(executable: codex, codexHome: root,
                                                     accountID: "sample-account", dates: dates, session: session)
        #expect(batch.days.map(\.date) == ["2026-12-01"])
        #expect(StubUsageEndpoint.takeRequests(for: dates.lowerBound) == ["daily-workspace-usage-counts", "daily-token-usage-breakdown"])
        let diagnostics = Mutex<[SynchronizationDiagnostic]>([])
        let capture: @Sendable (SynchronizationDiagnostic) -> Void = { issue in diagnostics.withLock { $0.append(issue) } }
        do {
            _ = try await CloudUsageClient.fetch(executable: codex, codexHome: root, accountID: "other",
                                                 dates: dates, session: session, onDiagnostic: capture)
            Issue.record("A credential for another account should be rejected before fetching usage.")
        } catch CloudUsageClient.FetchError.unexpectedAccount {
        }
        #expect(StubUsageEndpoint.takeRequests(for: dates.lowerBound).isEmpty)
        #expect(diagnostics.withLock { $0.map(\.operation) } == ["cloud_usage.auth"])

        let noCloudDate = "2026-12-03"
        let noCloud = try await CloudUsageClient.fetch(executable: codex, codexHome: root, accountID: "sample-account",
                                                        dates: noCloudDate...noCloudDate, session: session)
        #expect(noCloud.days.isEmpty)
        #expect(noCloud.through == noCloudDate)
        #expect(StubUsageEndpoint.takeRequests(for: noCloudDate) == ["daily-workspace-usage-counts"])

        let zeroDate = "2026-12-06"
        let zeroUsage = try await CloudUsageClient.fetch(executable: codex, codexHome: root, accountID: "sample-account",
                                                         dates: zeroDate...zeroDate, session: session)
        #expect(zeroUsage.days.first?.clearedClientIDs == ["CODEX_WORK_WEB"])
        #expect(StubUsageEndpoint.takeRequests(for: zeroDate) == ["daily-workspace-usage-counts"])

        let desktopDate = "2026-12-05"
        let desktop = try await CloudUsageClient.fetch(executable: codex, codexHome: root, accountID: "sample-account",
                                                        dates: desktopDate...desktopDate, session: session)
        #expect(desktop.days.first?.models.first?.inferredFromLocalClient == true)
        #expect(StubUsageEndpoint.takeRequests(for: desktopDate) == ["daily-workspace-usage-counts", "daily-token-usage-breakdown"])

        for (date, expected) in [("2026-12-02", ["daily-workspace-usage-counts"]),
                                 ("2026-12-04", ["daily-workspace-usage-counts", "daily-token-usage-breakdown"])] {
            do {
                _ = try await CloudUsageClient.fetch(executable: codex, codexHome: root, accountID: "sample-account",
                                                     dates: date...date, session: session, onDiagnostic: capture)
                Issue.record("A 401 should end the sync without retries.")
            } catch CloudUsageClient.FetchError.httpStatus(401) {
            }
            #expect(StubUsageEndpoint.takeRequests(for: date) == expected)
        }
        let failures = diagnostics.withLock { $0 }
        #expect(failures.map(\.operation) == ["cloud_usage.auth", "cloud_usage.daily_workspace_usage_counts",
                                             "cloud_usage.daily_token_usage_breakdown"])
        #expect(failures.map(\.reason) == ["unexpected_account", "http_status", "http_status"])
        #expect(failures.map(\.code) == [nil, 401, 401])
        #expect(failures.allSatisfy { $0.errorMessage == nil })
        let authRequests = try String(contentsOf: root.appendingPathComponent("auth-requests"), encoding: .utf8).split(separator: "\n")
        #expect(authRequests.count == 7)
        try Data().write(to: root.appendingPathComponent("fail-auth"))
        await #expect(throws: CodexAPIError.self) {
            _ = try await CloudUsageClient.fetch(executable: codex, codexHome: root, accountID: "sample-account",
                                                 dates: dates, session: session, onDiagnostic: capture)
        }
        let authFailure = try #require(diagnostics.withLock { $0.last })
        #expect(authFailure.operation == "cloud_usage.auth")
        #expect(authFailure.reason == "rpc_error")
        #expect(authFailure.code == -32001)
        #expect(authFailure.errorMessage == nil)
        #expect(authRequests.allSatisfy { $0.contains(#""refreshToken":false"#) })
    }

    private func reportsForDay(extraAttribution: String = "", credits: Int = 2, speed: String = "standard") throws -> [CloudUsageDay] {
        try CloudUsageDay.decodeReports(accountID: "sample-account", activity: Data("""
            {"balance_unit":"credit","data":[{"date":"2026-12-01","clients":[
              {"client_id":"CODEX_WORK_WEB","credits":\(credits),"uncached_text_input_tokens":10,
               "cached_text_input_tokens":35,"text_output_tokens":5,"text_total_tokens":50},
              {"client_id":"CODEX_DESKTOP_APP","credits":5}
            ]}]}
            """.utf8), attribution: Data("""
            {"units":"percent","data":[{"date":"2026-12-01","attribution":[
              {"surface":"work_web","model":"gpt-6.2-sol","thread_source":"user","value":1},
              {"surface":"desktop_app","model":"gpt-6.2-sol","thread_source":"user","value":8},
              {"surface":"desktop_app","model":"gpt-6.2-sol","thread_source":"cloud_threads.create","value":2}\(extraAttribution)
            ], "models":[{"model":"gpt-6.2-sol","speed":"\(speed)","credits":11}]}]}
            """.utf8))
    }
}

private final class StubUsageEndpoint: URLProtocol {
    static let token = "a." + Data(#"{"https://api.openai.com/auth":{"chatgpt_account_id":"sample-account"}}"#.utf8)
        .base64EncodedString().replacingOccurrences(of: "=", with: "") + ".a"
    private static let requests = Mutex<[String: [String]]>([:])

    static func takeRequests(for date: String) -> [String] {
        requests.withLock { $0.removeValue(forKey: date) ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ApplicationInfo.version
        guard let url = request.url, url.host == "chatgpt.com", url.scheme == "https",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.token)",
              request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "sample-account",
              request.value(forHTTPHeaderField: "User-Agent") == "TokenTick/\(version)",
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let date = query.first(where: { $0.name == "start_date" })?.value,
              query.contains(URLQueryItem(name: "end_date", value: date)) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.requests.withLock { $0[date, default: []].append(url.lastPathComponent) }
        let status: Int
        let body: String
        switch url.path {
        case "/backend-api/wham/analytics/daily-workspace-usage-counts":
            let source = date == "2026-12-03" ? "CODEX_CLI" : date == "2026-12-05" ? "CODEX_DESKTOP_APP" : "CODEX_WORK_WEB"
            let usage = date == "2026-12-06" ? 0 : 1
            status = date == "2026-12-02" ? 401 : 200
            body = """
            {"balance_unit":"credit","data":[{"date":"\(date)","clients":[{"client_id":"\(source)","text_total_tokens":\(usage),"credits":\(usage)}]},
            {"date":"2026-11-30","clients":[{"client_id":"CODEX_WORK_WEB","text_total_tokens":1}]}]}
            """
        case "/backend-api/wham/usage/daily-token-usage-breakdown":
            status = date == "2026-12-04" ? 401 : 200
            body = date == "2026-12-05" ? """
                {"units":"percent","data":[{"date":"\(date)","attribution":[
                  {"surface":"desktop_app","model":"gpt-6.2-sol","thread_source":"cloud_threads.create","value":1}
                ]}]}
                """ : #"{"data":[]}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
