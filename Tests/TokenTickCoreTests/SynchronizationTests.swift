import Foundation
import GRDB
import Testing
import Synchronization
@testable import TokenTickCore

struct SynchronizationTests {
    @Test func localOnlySyncKeepsSuccessfulPrefixAndPersistsPartialReport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try writeLog(root: root, malformed: true, creator: "local-creator")
        let diagnostics = Mutex<[SynchronizationDiagnostic]>([])
        let report = try await UsageSynchronizer(store: store).synchronize(scope: .local, codexHome: root,
            onDiagnostic: { diagnostic in diagnostics.withLock { $0.append(diagnostic) } })
        #expect(diagnostics.withLock { $0.first?.reason } == "parse")
        #expect(diagnostics.withLock { $0.first?.errorMessage?.contains(".jsonl:4:") } == true)
        #expect(report.scan?.insertedRequests == 1 && report.scan?.issueCount == 1)
        #expect(report.prices == nil && report.api == nil)
        #expect(report.statistics?.rebuilt == true && report.issues.count == 1)
        #expect(report.finishedAt != nil)
        #expect(try store.usageSummaries(grouping: .total).first?.totalTokens == 10)
        #expect(try store.lastSynchronizationReport()?.scan?.issueCount == 1)
        let repeated = try await UsageSynchronizer(store: store).synchronize(scope: .local, codexHome: root)
        #expect(repeated.scan?.insertedRequests == 0)
        #expect(repeated.statistics?.rebuilt == false)
        #expect(try store.usageSummaries(grouping: .total).first?.totalTokens == 10)
    }

    @Test func unavailableAPIStillLeavesLocalFactsPricesAndStatisticsUsable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let date = Date().formatted(.iso8601.year().month().day().dateSeparator(.dash))
        _ = try store.savePrices(UsagePricingTests.prices(date: date), date: date)
        try writeLog(root: root, malformed: false)
        let report = try await UsageSynchronizer(store: store).synchronize(codexHome: root,
            codexExecutable: root.appendingPathComponent("missing-codex"))
        #expect(report.scan?.insertedRequests == 1)
        #expect(report.prices?.alreadySynced == true)
        #expect(report.reprice?.examined == 0)
        #expect(report.api == nil && report.issues.count == 1)
        #expect(report.statistics?.rebuilt == true)
        #expect(try store.usageSummaries(grouping: .total).first?.knownAmountNanoUSD == 180_000)
        #expect(try store.lastSynchronizationReport()?.scope == .all)
    }

    @Test func publishesCurrentLimitsWhileLocalScanHoldsWriteLock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let date = Date().formatted(.iso8601.year().month().day().dateSeparator(.dash))
        _ = try store.savePrices(UsagePricingTests.prices(date: date), date: date)
        try writeLog(root: root, malformed: false)
        let executable = root.appendingPathComponent("codex-fixture")
        let script = """
        #!/bin/sh
        while [ ! -f "$CODEX_HOME/scan-started" ]; do sleep 0.01; done
        i=0
        while IFS= read -r line; do
          case "$line" in
            *'"method":"initialized"'*) continue ;;
          esac
          i=$((i + 1))
          case "$line" in
            *'account/rateLimits/read'*) value='\(CodexAPITests.limits)' ;;
            *) value='{}' ;;
          esac
          printf '{"id":%s,"result":%s}\\n' "$i" "$value"
        done
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let published = Mutex(false)
        let report = try await UsageSynchronizer(store: store).synchronize(codexHome: root,
            codexExecutable: executable, onProgress: { progress in
                guard progress.scan != nil else { return }
                // The scanner invokes file progress while still holding its write lock.
                FileManager.default.createFile(atPath: root.appendingPathComponent("scan-started").path, contents: Data())
                let deadline = Date().addingTimeInterval(5)
                while !published.withLock({ $0 }), Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
                #expect(published.withLock { $0 })
            }, onCurrentLimits: { snapshot, _ in
                #expect(snapshot?.accountID == "account-a")
                published.withLock { $0 = true }
            })
        #expect(published.withLock { $0 })
        #expect(report.scan?.insertedRequests == 1)
        #expect(report.api?.currentLimits?.accountID == "account-a")
    }

    @Test func cancellationStopsPendingAPIAndKeepsConcurrentLocalFacts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try writeLog(root: root, malformed: false, creator: "local-creator")
        let executable = root.appendingPathComponent("codex-fixture")
        try """
        #!/bin/sh
        touch "$CODEX_HOME/api-started"
        while IFS= read -r line; do :; done
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let scanned = Mutex(false)
        let diagnostics = Mutex<[SynchronizationDiagnostic]>([])
        let task = Task {
            try await UsageSynchronizer(store: store).synchronize(codexHome: root,
                codexExecutable: executable, onProgress: { progress in
                    if progress.scan != nil { scanned.withLock { $0 = true } }
                }, onDiagnostic: { diagnostic in diagnostics.withLock { $0.append(diagnostic) } })
        }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if scanned.withLock({ $0 }), FileManager.default.fileExists(atPath: root.appendingPathComponent("api-started").path),
               try store.tableCounts()["usage"] == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(scanned.withLock { $0 })
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("api-started").path))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Cancelled synchronization must throw")
        } catch is CancellationError { }
        #expect(try store.tableCounts()["usage"] == 1)
        #expect(try store.lastSynchronizationReport() == nil)
        #expect(diagnostics.withLock { $0.isEmpty })
    }

    @Test func accountlessLogsReuseTheFirstLimitsReadWhileEmailVerificationIsBlocked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let date = Date().formatted(.iso8601.year().month().day().dateSeparator(.dash))
        _ = try store.savePrices(UsagePricingTests.prices(date: date), date: date)
        let executable = try accountFixture(root: root)
        try Data().write(to: root.appendingPathComponent("auth.json"))
        try writeLog(root: root, malformed: false)
        try writeLog(root: root, malformed: false, id: "00000000-0000-0000-0000-000000000008")
        let synchronizer = UsageSynchronizer(store: store)
        let blocked = root.appendingPathComponent("block-final-limits")
        try Data().write(to: blocked)

        let task = Task {
            try await synchronizer.synchronize(codexHome: root, codexExecutable: executable)
        }
        defer { task.cancel() }
        let refreshStarted = root.appendingPathComponent("final-limits-started").path
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: refreshStarted), try store.tableCounts()["usage"] == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: refreshStarted))
        #expect(try store.usageRecords().rows.map(\.accountID) == ["account-a", "account-a"])
        try FileManager.default.removeItem(at: blocked)
        let report = try await task.value
        #expect(report.scan?.insertedRequests == 2)
        #expect(report.api?.accountAvailable == true)
        let rpc = root.appendingPathComponent("rpc")
        let startup = try String(contentsOf: rpc, encoding: .utf8)
        #expect(startup.components(separatedBy: "account/rateLimits/read").count == 3)
        #expect(startup.components(separatedBy: "account/read").count == 2)
        #expect(!startup.contains("account/usage/read"))

        for scope: SynchronizationScope in [.api, .remote] {
            try Data().write(to: rpc)
            let refresh = try await synchronizer.synchronize(scope: scope, codexHome: root, codexExecutable: executable)
            #expect(refresh.api?.accountAvailable == true)
            let next = try String(contentsOf: rpc, encoding: .utf8)
            #expect(next.components(separatedBy: "account/rateLimits/read").count == 2)
            #expect(!next.contains("account/read") && !next.contains("account/usage/read"))
        }
    }

    @Test func skydiveOnlyScanUsesTheCurrentLimitsAccountWithoutAnotherSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let date = Date().formatted(.iso8601.year().month().day().dateSeparator(.dash))
        _ = try store.savePrices(UsagePricingTests.prices(date: date), date: date)
        let executable = try accountFixture(root: root)
        let folder = root.appendingPathComponent("skydive/LocalInputStatistics")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let activity = try DatabaseQueue(path: folder.appendingPathComponent("activity.sqlite3").path)
        try await activity.write { db in
            try db.execute(sql: """
                CREATE TABLE activity(local_hour TEXT,metric TEXT,total REAL);
                INSERT INTO activity VALUES ('2026-01-01T00','activeSeconds',30);
                """)
        }
        let report = try await UsageSynchronizer(store: store).synchronize(codexHome: root, codexExecutable: executable)
        #expect(report.scan?.skydiveChanged == true)
        #expect(try store.usageRecords().rows.map(\.accountID) == ["account-a"])
        let calls = try String(contentsOf: root.appendingPathComponent("rpc"), encoding: .utf8)
        #expect(calls.components(separatedBy: "account/rateLimits/read").count == 2)
        #expect(calls.components(separatedBy: "account/read").count == 2)
    }

    @Test func knownAccountsAndUnchangedFilesDoNotQuerySourceLogin() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let executable = try accountFixture(root: root)
        let synchronizer = UsageSynchronizer(store: store)
        try writeLog(root: root, malformed: false, creator: "creator")
        _ = try await synchronizer.synchronize(scope: .local, codexHome: root, codexExecutable: executable)
        let repeated = try await synchronizer.synchronize(scope: .local, codexHome: root, codexExecutable: executable)
        #expect(repeated.scan?.unchangedFiles == 1)
        #expect(try store.usageRecords().rows.map(\.accountID) == ["creator"])
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("rpc").path))
    }

    @Test func failedAccountLookupIsAttemptedOnceAndDoesNotPreventLaterScans() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let executable = try accountFixture(root: root)
        let blocked = root.appendingPathComponent("fail-account")
        try Data().write(to: blocked)
        let synchronizer = UsageSynchronizer(store: store)
        try writeLog(root: root, malformed: false)
        try writeLog(root: root, malformed: false, id: "00000000-0000-0000-0000-000000000008")

        let warnings = Mutex<[SynchronizationDiagnostic]>([])
        let first = try await synchronizer.synchronize(scope: .local, codexHome: root, codexExecutable: executable,
            onDiagnostic: { diagnostic in warnings.withLock { $0.append(diagnostic) } })
        let fallback = warnings.withLock { $0.filter { $0.operation == "sync.account_fallback" } }
        #expect(fallback.count == 1)
        #expect(fallback.first?.warning == true)
        #expect(fallback.first?.errorMessage == nil)
        #expect(first.scan?.insertedRequests == 2)
        #expect(try store.usageRecords().rows.map(\.accountID) == [nil, nil])
        let rpc = root.appendingPathComponent("rpc")
        let firstCommands = try String(contentsOf: rpc, encoding: .utf8)
        #expect(firstCommands.components(separatedBy: "account/rateLimits/read").count == 2)

        try FileManager.default.removeItem(at: blocked)
        try writeLog(root: root, malformed: false, id: "00000000-0000-0000-0000-000000000009")
        let second = try await synchronizer.synchronize(scope: .local, codexHome: root, codexExecutable: executable)
        #expect(second.scan?.insertedRequests == 1)
        #expect(second.scan?.unchangedFiles == 2)
        #expect(try store.usageRecords().rows.compactMap(\.accountID) == ["account-a"])
        let allCommands = try String(contentsOf: rpc, encoding: .utf8)
        #expect(allCommands.components(separatedBy: "account/rateLimits/read").count == 3)
    }

    @Test func apiFailureIsDistinctFromConfirmedMissingAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let failed = Mutex(false)
        let diagnostics = Mutex<[SynchronizationDiagnostic]>([])
        let report = try await UsageSynchronizer(store: store).synchronize(scope: .api, codexHome: root,
            codexExecutable: root.appendingPathComponent("missing-codex"),
            onCurrentLimits: { _, _ in Issue.record("A transport failure must not clear cached display data") },
            onAPIFailure: { failed.withLock { $0 = true } },
            onDiagnostic: { diagnostic in diagnostics.withLock { $0.append(diagnostic) } })
        #expect(diagnostics.withLock { $0.count } == 1)
        #expect(diagnostics.withLock { $0.first?.reason } == "missing_executable")
        #expect(diagnostics.withLock { $0.first?.operation } == "api.executable")
        #expect(failed.withLock { $0 })
        #expect(report.api == nil && !report.issues.isEmpty)
    }

    @Test func fallbackStopsAfterInitializationEvenWhenAccountReadFails() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ready = try accountFixture(root: root)
        try Data().write(to: root.appendingPathComponent("fail-account"))
        let broken = root.appendingPathComponent("broken")
        try Data("#!/bin/sh\nread -r line\necho 'invalid'\n".utf8).write(to: broken)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: broken.path)
        let missing = root.appendingPathComponent("removed")
        let session = try CodexAPIClient.openSession(executables: [missing, broken, ready], codexHome: root)
        defer { session.close() }
        #expect(throws: CodexAPIError.self) { try DeviceAccount.read(session: session) }
        let calls = try String(contentsOf: root.appendingPathComponent("rpc"), encoding: .utf8)
        #expect(calls.split(separator: "\n").count == 2)
        #expect(throws: CodexAPIError.self) { try DeviceAccount.read(root: root, executable: broken) }
    }

    private func accountFixture(root: URL) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("codex-fixture")
        try """
        #!/bin/sh
        i=0
        while IFS= read -r line; do
          case "$line" in
            *'"method":"initialized"'*) continue ;;
          esac
          printf '%s\\n' "$line" >> "$CODEX_HOME/rpc"
          i=$((i + 1))
          case "$line" in
            *'account/rateLimits/read'*)
              if [ -f "$CODEX_HOME/fail-account" ]; then exit 1; fi
              if [ "$i" = 4 ] && [ -f "$CODEX_HOME/block-final-limits" ]; then
                touch "$CODEX_HOME/final-limits-started"
                while [ -f "$CODEX_HOME/block-final-limits" ]; do sleep 0.01; done
              fi
              value='\(CodexAPITests.limits)' ;;
            *'account/read'*) value='{"account":{"type":"chatgpt","email":"member@example.test"}}' ;;
            *) value='{}' ;;
          esac
          printf '{"id":%s,"result":%s}\\n' "$i" "$value"
        done
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable
    }

    private func writeLog(root: URL, malformed: Bool, creator: String? = nil, id: String = "00000000-0000-0000-0000-000000000007") throws {
        let folder = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let date = Date().formatted(.iso8601)
        let usage = #"{"input_tokens":8,"output_tokens":2,"cached_input_tokens":0,"cache_write_input_tokens":0,"total_tokens":10}"#
        let account = creator.map { ",\"creator_account_id\":\"\($0)\"" } ?? ""
        let text = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id)\"\(account)}}\n"
            + "{\"type\":\"turn_context\",\"payload\":{\"turn_id\":\"turn-\(id)\",\"model\":\"gpt-6-astra\",\"service_tier\":\"default\"}}\n"
            + "{\"timestamp\":\"\(date)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":\(usage),\"last_token_usage\":\(usage)}}}\n"
            + (malformed ? "{bad-json}\n" : "")
        try text.write(to: folder.appendingPathComponent("rollout-2026-09-09T00-00-00-\(id).jsonl"), atomically: true, encoding: .utf8)
    }
}
