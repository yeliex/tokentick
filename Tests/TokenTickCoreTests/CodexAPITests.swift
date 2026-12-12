import Darwin
import Foundation
import Testing
import Synchronization
@testable import TokenTickCore

struct CodexAPITests {
    @Test func rpcDiagnosticsPreserveServerMessageAndDecodingCategory() {
        let diagnostic = SynchronizationDiagnostic(error: CodexAPIError.rpc(-32603, message: "HTTP 503: upstream unavailable"), operation: "api.limits")
        #expect(diagnostic.errorMessage == "HTTP 503: upstream unavailable")
        #expect(diagnostic.code == -32603)
        let decoding = SynchronizationDiagnostic(error: DecodingError.typeMismatch(Int.self,
            .init(codingPath: [], debugDescription: "Expected an integer")), operation: "api.limits")
        #expect(decoding.decodingFailure == "type_mismatch")
        #expect(decoding.errorMessage?.contains("Expected an integer") == true)
    }

    @Test(arguments: ["Codex.app", "ChatGPT.app"], ["codex", "codex-cli/bin/codex"])
    func prefersBundledExecutableUnlessExplicitlyOverridden(app: String, entry: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let system = root.appendingPathComponent("Applications")
        let user = root.appendingPathComponent("User/Applications")
        let cli = user.appendingPathComponent("\(app)/Contents/Resources/\(entry)")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: cli)
        #expect(throws: CodexAPIError.self) {
            try CodexAPIClient.resolveExecutables(path: "", applicationDirectories: [system, user])
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        #expect(try CodexAPIClient.resolveExecutables(path: "", applicationDirectories: [system, user]) == [cli])
        #expect(throws: CodexAPIError.self) {
            try CodexAPIClient.resolveExecutables(explicit: root.appendingPathComponent("missing"), path: "", applicationDirectories: [user])
        }
        let pathCLI = root.appendingPathComponent("codex")
        try FileManager.default.copyItem(at: cli, to: pathCLI)
        let other = app == "Codex.app" ? "ChatGPT.app" : "Codex.app"
        let systemCLI = system.appendingPathComponent("\(other)/Contents/Resources/codex")
        try FileManager.default.createDirectory(at: systemCLI.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: cli, to: systemCLI)
        let bundled = app == "Codex.app" ? [cli, systemCLI] : [systemCLI, cli]
        #expect(try CodexAPIClient.resolveExecutables(path: "\(root.path):\(root.path)", applicationDirectories: [system, user])
            == bundled + [pathCLI])
        #expect(try CodexAPIClient.resolveExecutables(explicit: pathCLI, path: root.path, applicationDirectories: [user]) == [pathCLI])
    }

    @Test func cancellationStopsFallback() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            return try CodexAPIClient.openSession(executables: [root, root], codexHome: root).close()
        }
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }

    @Test func priceDiagnosticsPreserveHTTPStatusAndCancellation() {
        let failure = SynchronizationDiagnostic(error: PriceSynchronizer.SyncError.httpStatus(503), operation: "sync.prices")
        #expect(failure.code == 503)
        #expect(failure.reason == "http_status")
        #expect(SynchronizationDiagnostic(error: CancellationError(), operation: "sync.prices").isCancellation)
        #expect(SynchronizationDiagnostic(error: URLError(.cancelled), operation: "sync.prices").isCancellation)
    }

    @Test func scanDiagnosticsKeepOneSamplePerReason() {
        var report = ScanReport()
        for _ in 0..<150 { report.addIssue("parse", ScanIssue(fileName: "private-file", line: 1, message: "private-body")) }
        report.addIssue("empty_source", ScanIssue(fileName: "private-root", line: nil, message: "empty"))
        #expect(report.issues.count == 100)
        #expect(report.diagnosticCounts == ["parse": 150])
        #expect(report.diagnosticSamples.count == 1)
        #expect(report.diagnosticSamples["parse"]?.fileName == "private-file")
    }

    @Test func diagnosticsKeepDescriptionAndRPCCodeWithoutArbitraryMetadata() {
        let error = NSError(domain: "secret-account", code: 42, userInfo: [NSLocalizedDescriptionKey: "secret-token /Users/private SQL"])
        let diagnostic = SynchronizationDiagnostic(error: error, operation: "sync.logs")
        #expect(diagnostic.reason == "operation_failed")
        #expect(diagnostic.code == 42)
        #expect(diagnostic.errorMessage == "secret-token /Users/private SQL")
        #expect(!String(describing: diagnostic).contains("secret-account"))
        let rpc = SynchronizationDiagnostic(error: CodexAPIError.rpc(-32601), operation: "api.limits")
        #expect(rpc.reason == "rpc_error")
        #expect(rpc.code == -32601)
    }

    static let limits = #"{"accountId":"account-a","rateLimits":{"limitId":"legacy","primary":{"usedPercent":99,"windowDurationMins":300,"resetsAt":40000}},"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":20000},"secondary":{"usedPercent":23,"windowDurationMins":10080,"resetsAt":800000}}}}"#
    @Test func observationsAreAccountScopedIdempotentAndNotAddedToLocalUsage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let limits = try JSONDecoder().decode(CodexRateLimits.self, from: Data(Self.limits.utf8))
        for _ in 0..<2 {
            let report = try store.saveAPIObservation(limits: limits, observedAt: Date(timeIntervalSince1970: 100))
            #expect(report.accountID == "account-a")
            #expect(report.savedWindows == 0)
            #expect(report.currentLimits?.windows.count == 2)
        }
        #expect(try store.tableCounts()["weekly_limit_cycles"] == 0)
        #expect(try store.usageSummaries().isEmpty)
        #expect(try store.weeklyLimitHistory().rows.isEmpty)
        #expect(try store.status().apiLastReport?.currentLimits == nil)
    }

    @Test func realTimeSnapshotsAreNotRestoredAndMissingWeeklyBoundaryIsNotInvented() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let missing = try JSONDecoder().decode(CodexRateLimits.self, from: Data(#"{"accountId":"account-b","rateLimits":{"limitId":"codex","primary":{"usedPercent":0,"windowDurationMins":10080,"resetsAt":null}}}"#.utf8))
        let report = try store.saveAPIObservation(limits: missing, observedAt: Date())
        #expect(report.skippedWindows == 1)
        #expect(report.currentLimits?.windows.count == 1)
        #expect(try store.tableCounts()["weekly_limit_cycles"] == 0)
        #expect(try store.status().apiLastReport?.currentLimits == nil)
    }

    @Test(arguments: ["switched", "profile-unavailable", "success"])
    func stdioIntegrationRefreshesLimitsAndProfileWithoutDailyUsage(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let executable = root.appendingPathComponent("codex-fixture")
        let latestLimits = Self.limits
            .replacingOccurrences(of: "account-a", with: mode == "switched" ? "account-b" : "account-a")
            .replacingOccurrences(of: "\"usedPercent\":12", with: "\"usedPercent\":13")
        let script = """
        #!/bin/sh
        i=0
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> "$CODEX_HOME/rpc"
          case "$line" in
            *'"method":"initialized"'*) continue ;;
          esac
          i=$((i + 1))
          case "$line" in
            *'account/rateLimits/read'*)
              case "$i" in
                4) value='\(latestLimits)' ;;
                *) value='\(Self.limits)' ;;
              esac ;;
            *'account/read'*) value='{"account":{"type":"chatgpt","email":"member@example.com"}}' ;;
            *) value='{}' ;;
          esac
          printf '%s\\n' '{"method":"notification/example","params":{}}'
          if [ "$i" = 3 ] && [ '\(mode)' = profile-unavailable ]; then
            printf '{"id":%s,"error":{"code":-32601,"message":"Profile unavailable"}}\\n' "$i"
            continue
          fi
          printf '{"id":%s,"result":%s}\\n' "$i" "$value"
        done
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let diagnostics = Mutex<[SynchronizationDiagnostic]>([])
        let report = try await CodexAPIClient.synchronize(store: store, executable: executable, codexHome: root,
            onDiagnostic: { diagnostic in diagnostics.withLock { $0.append(diagnostic) } })
        let rpc = try String(contentsOf: root.appendingPathComponent("rpc"), encoding: .utf8)
        let requests = try rpc.split(separator: "\n").map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        #expect(requests.compactMap { $0["method"] as? String } == [
            "initialize", "initialized", "account/rateLimits/read", "account/read", "account/rateLimits/read"
        ])
        let profile = requests.first { $0["method"] as? String == "account/read" }
        let params = profile?["params"] as? [String: Any]
        #expect(params?["refreshToken"] as? Bool == false)
        let captured = diagnostics.withLock { $0 }
        if mode == "profile-unavailable" {
            #expect(captured.count == 1)
            #expect(captured.first?.operation == "api.account_profile")
            #expect(captured.first?.code == -32601)
            #expect(captured.first?.rpcMethod == "account/read")
            #expect(captured.first?.warning == true)
            #expect((captured.first?.durationMilliseconds ?? -1) >= 0)
            #expect(captured.first?.errorMessage != nil)
        } else if mode == "success" { #expect(captured.isEmpty) }
        else { #expect(captured.first?.reason == "account_changed") }
        #expect((report.issue != nil) == (mode == "switched"))
        #expect(report.accountEmail == (mode == "success" ? "member@example.com" : nil))
        #expect(report.currentLimits?.accountID == (mode == "switched" ? "account-b" : "account-a"))
        #expect(report.currentLimits?.windows.first(where: { $0.kind == "primary" })?.usedPercent == 13)
    }

    @Test func unresponsiveAppServerCleanupAfterSuspensionIsBoundedAndIdempotent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("codex-fixture")
        let pidFile = root.appendingPathComponent("pid")
        let script = """
        #!/bin/sh
        trap '' TERM
        echo $$ > "$PID_FILE"
        IFS= read -r line
        printf '%s\\n' '{"id":1,"result":{}}'
        IFS= read -r line
        exec /bin/sleep 30
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let session = try CodexAPISession(executable: executable, arguments: [], environment: ["PID_FILE": pidFile.path])
        defer { session.close() }
        let pid = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        try await Task.sleep(for: .milliseconds(20))
        let started = ContinuousClock.now
        session.close()
        session.close()
        #expect(started.duration(to: .now) < .seconds(2))
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while kill(pid, 0) == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test func stalledAppServerHasBoundedTimeout() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("codex-fixture")
        try "#!/bin/sh\nexec /bin/sleep 5\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let started = Date()
        #expect(throws: CodexAPIError.self) { try CodexAPISession(executable: executable, codexHome: root, timeout: 0.05) }
        #expect(Date().timeIntervalSince(started) < 2)
    }
}
