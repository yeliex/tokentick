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

    @Test func quotaRefreshReusesEmailOnlyForTheConfirmedWorkspaceAndLogin() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write("synthetic stamp", to: "auth.json")
        let first = try await fixture.refresh()
        let repeated = try await fixture.refresh()
        #expect(first.accountEmail == "a@example.invalid")
        #expect(repeated.accountEmail == first.accountEmail)
        #expect(try fixture.methods() == ["initialize", "limits", "profile", "initialize", "limits"])

        // Same workspace can contain several users. A new login stamp still needs a new profile.
        try fixture.write("new synthetic stamp", to: "auth.json")
        try fixture.write(Fixture.profile("new-member", account: "account-a"), to: "profile")
        let sameWorkspace = try await fixture.refresh()
        #expect(sameWorkspace.accountEmail == "new-member@example.invalid")
        #expect(Array(try fixture.methods().suffix(3)) == ["initialize", "limits", "profile"])

        try fixture.write(Self.limits.replacingOccurrences(of: "account-a", with: "account-b"), to: "limits")
        try fixture.write("", to: "rpc")
        let mismatch = try await fixture.refresh()
        #expect(mismatch.currentLimits?.accountID == "account-b" && mismatch.accountEmail == nil)
        #expect(try fixture.methods() == ["initialize", "limits", "profile"])
        let stored = try #require(fixture.store.status().apiLastReport)
        #expect(stored.accountID == "account-b" && stored.accountEmail == nil)
        try fixture.write(Fixture.profile("b", account: "account-b"), to: "profile")
        let switched = try await fixture.refresh()
        #expect(switched.accountEmail == "b@example.invalid")
        #expect(Array(try fixture.methods().suffix(3)) == ["initialize", "limits", "profile"])
        #expect(try fixture.store.status().apiLastReport?.accountEmail == "b@example.invalid")
    }

    @Test(arguments: ["legacy", "profile_error", "no_file"])
    func quotaProfileFallbacksPreserveAuthoritativeLimits(mode: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        if mode != "no_file" { try fixture.write("synthetic stamp", to: "auth.json") }
        if mode == "legacy" {
            try fixture.write(Fixture.profile("a", account: nil), to: "profile")
        } else if mode == "profile_error" {
            try fixture.write("", to: "profile-error")
        }
        let diagnostics = Mutex<[SynchronizationDiagnostic]>([])
        let result = try await CodexAPIClient.synchronize(store: fixture.store, executable: fixture.executable,
            codexHome: fixture.root, onDiagnostic: { diagnostic in diagnostics.withLock { $0.append(diagnostic) } })
        #expect(try fixture.methods() == ["initialize", "limits", "profile"] + (mode == "legacy" ? ["limits"] : []))
        #expect(result.currentLimits?.windows.map(\.usedPercent) == [12, 23])
        #expect(result.currentLimits?.accountID == "account-a")
        #expect(result.accountEmail == (mode == "profile_error" ? nil : "a@example.invalid"))
        let captured = diagnostics.withLock { $0 }
        #expect(captured.count == (mode == "profile_error" ? 1 : 0))
        if mode == "profile_error" {
            #expect(captured.first?.operation == "api.account_profile")
            #expect(captured.first?.rpcMethod == "account/read" && captured.first?.code == -32601)
            #expect(captured.first?.warning == true)
            #expect((captured.first?.durationMilliseconds ?? -1) >= 0)
            #expect(captured.first?.errorMessage != nil)
        }
        if mode == "no_file" {
            _ = try await fixture.refresh()
            #expect(Array(try fixture.methods().suffix(3)) == ["initialize", "limits", "profile"])
        }
    }

    @Test func delayedLimitsAreDiscardedAfterLoginChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.write("synthetic stamp", to: "auth.json")
        try fixture.write("", to: "pause-first")
        let old = Task {
            try await CodexAPIClient.synchronize(store: fixture.store, executable: fixture.executable, codexHome: fixture.root,
                onAccountID: { _, _ in Issue.record("Superseded accounts must not reach the scanner") },
                onCurrentLimits: { _, _ in Issue.record("Superseded limits must not reach the display") })
        }
        defer { old.cancel() }
        let claimed = fixture.root.appendingPathComponent("pause-claimed")
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: claimed.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: claimed.path))
        try fixture.write(Self.limits.replacingOccurrences(of: "account-a", with: "account-b"), to: "limits")
        try fixture.write(Fixture.profile("b", account: "account-b"), to: "profile")
        try fixture.write("new synthetic stamp", to: "auth.json")
        try FileManager.default.removeItem(at: claimed)
        do {
            _ = try await old.value
            Issue.record("Expected the old login's request to be discarded")
        } catch CodexAPIError.accountChanged { }
        #expect(try fixture.store.status().apiLastReport == nil)
        let current = try await fixture.refresh()
        #expect(current.accountID == "account-b" && current.accountEmail == "b@example.invalid")
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store: UsageStore
        var executable: URL { root.appendingPathComponent("codex-fixture") }

        static func profile(_ member: String, account: String?) -> String {
            let routing = account.map { ",\"workspaceRouting\":{\"chatgptAccountId\":\"\($0)\"}" } ?? ""
            return #"{"account":{"type":"chatgpt","email":"\#(member)@example.invalid"}\#(routing)}"#
        }

        init() throws {
            store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
            try write(CodexAPITests.limits, to: "limits")
            try write(Self.profile("a", account: "account-a"), to: "profile")
            try write("""
        #!/bin/sh
        i=0
        cd "$CODEX_HOME" || exit 1
        while IFS= read -r line; do
          case "$line" in
            *'"method":"initialized"'*) continue ;;
          esac
          i=$((i + 1))
          case "$line" in
            *'account/rateLimits/read'*)
              method=limits; error=; value=$(cat limits)
              if [ -f pause-first ]; then
                mv pause-first pause-claimed
                while [ -f pause-claimed ]; do sleep 0.01; done
              fi ;;
            *'account/read'*) method=profile; error=profile-error; value=$(cat profile) ;;
            *'account/usage/read'*) exit 1 ;;
            *) method=initialize; error=; value='{}' ;;
          esac
          printf '%s\\n' "$method" >> rpc
          printf '%s\\n' '{"method":"notification/example","params":{}}'
          if [ -n "$error" ] && [ -f "$error" ]; then
            printf '{"id":%s,"error":{"code":-32601,"message":"secret-must-not-leak"}}\\n' "$i"
            continue
          fi
          printf '{"id":%s,"result":%s}\\n' "$i" "$value"
        done
        """, to: "codex-fixture")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func refresh() async throws -> APISyncReport {
            try await CodexAPIClient.synchronize(store: store, executable: executable, codexHome: root)
        }

        func write(_ text: String, to name: String) throws {
            try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        func methods() throws -> [String] {
            try String(contentsOf: root.appendingPathComponent("rpc"), encoding: .utf8).split(separator: "\n").map(String.init)
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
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
