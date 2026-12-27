import Darwin
import Foundation

/// Read statistics through the installed Codex stdio protocol and let Codex manage authentication.
public struct CodexAPIClient: Sendable {
    private init() {}

    static func resolveExecutables(explicit: URL? = nil,
                                   path: String = (ProcessInfo.processInfo.environment["PATH"] ?? "")
                                     + ":/opt/homebrew/bin:/usr/local/bin",
                                   applicationDirectories: [URL] = [
                                     URL(fileURLWithPath: "/Applications"),
                                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
                                   ]) throws -> [URL] {
        // An explicit CLI selection must not silently fall back to a different installation.
        if let explicit {
            guard FileManager.default.isExecutableFile(atPath: explicit.path) else { throw CodexAPIError.missingExecutable }
            return [explicit]
        }
        var candidates: [URL] = []
        for app in ["Codex.app", "ChatGPT.app"] {
            for directory in applicationDirectories {
                let resources = directory.appendingPathComponent("\(app)/Contents/Resources")
                candidates.append(resources.appendingPathComponent("codex"))
                candidates.append(resources.appendingPathComponent("codex-cli/bin/codex"))
            }
        }
        candidates += path.split(separator: ":").map { URL(fileURLWithPath: "\($0)/codex") }
        var seen = Set<URL>()
        let executables = candidates.filter {
            FileManager.default.isExecutableFile(atPath: $0.path) && seen.insert($0.resolvingSymlinksInPath()).inserted
        }
        guard !executables.isEmpty else { throw CodexAPIError.missingExecutable }
        return executables
    }

    static func openSession(executables: [URL], codexHome: URL) throws -> CodexAPISession {
        var lastError: any Error = CodexAPIError.missingExecutable
        for executable in executables {
            try Task.checkCancellation()
            do { return try CodexAPISession(executable: executable, codexHome: codexHome) }
            catch { lastError = error }
        }
        throw lastError
    }

    public static func synchronize(store: UsageStore, executable: URL? = nil,
                                   codexHome: URL = LocalUsageScanner.defaultCodexHome,
                                   onAccountID: (@Sendable (CodexLoginStamp, String?) -> Void)? = nil,
                                   onCurrentLimits: (@Sendable (CurrentLimitSnapshot?, String?) async -> Void)? = nil,
                                   onFailure: (@Sendable () async -> Void)? = nil,
                                   onDiagnostic: (@Sendable (SynchronizationDiagnostic) -> Void)? = nil) async throws -> APISyncReport {
        let task = ActivityLog.detached(priority: .utility) {
            let login = CodexLoginStamp(home: codexHome)
            let requestedAt = Date()
            let validateLogin = {
                try Task.checkCancellation()
                guard login == CodexLoginStamp(home: codexHome) else {
                    throw CodexAPIError.accountChanged
                }
            }
            var operation = "api.executable"
            var activeSession: CodexAPISession?
            do {
                let executables = try resolveExecutables(explicit: executable)
                operation = "api.initialize"
                let session = try openSession(executables: executables, codexHome: codexHome)
                activeSession = session
                defer { session.close() }
                operation = "api.limits"
                var limits: CodexRateLimits = try session.request("account/rateLimits/read")
                var observedAt = Date()
                var limitsSourceJSON = session.lastResponseJSON
                try validateLogin()
                // The scanner only needs the workspace ID. Profile verification can take another RPC.
                onAccountID?(login, limits.accountID)
                var email: String?
                if let accountID = limits.accountID {
                    email = store.apiProfile.withLock { cached in
                        guard let profile = cached, profile.login == login, profile.accountID == accountID else {
                            cached = nil
                            return nil
                        }
                        return profile.email
                    }
                    if email == nil {
                        do {
                            let profile: CodexAccountResponse = try session.request("account/read", params: ["refreshToken": false])
                            if profile.accountID == accountID {
                                email = profile.subscriptionEmail
                            } else if profile.accountID == nil, login.hasAuthenticationFile, let candidate = profile.subscriptionEmail {
                                // Only older profiles without a workspace ID need a second limits read to verify the email.
                                try validateLogin()
                                limits = try session.request("account/rateLimits/read")
                                observedAt = Date()
                                limitsSourceJSON = session.lastResponseJSON
                                if limits.accountID == accountID { email = candidate }
                            }
                        } catch {
                            try validateLogin()
                            onDiagnostic?(session.diagnostic(error: error, operation: "api.account_profile", warning: true))
                        }
                    }
                }
                try validateLogin()
                operation = "api.validation"
                let report = try UsageStore.prepareAPIObservation(limits: limits, observedAt: observedAt,
                    limitsSourceJSON: limitsSourceJSON, accountEmail: email)
                store.apiProfile.withLock { cached in
                    if login.hasAuthenticationFile, let accountID = limits.accountID, let email {
                        cached = (login, accountID, email)
                    } else {
                        cached = nil
                    }
                }
                try validateLogin()
                // Display validated limits before waiting for the log scanner's database write lock.
                await onCurrentLimits?(report.currentLimits, email)
                operation = "api.storage"
                try store.saveAPIObservation(report, observedAt: observedAt, validateLogin: validateLogin)
                return report
            } catch is CancellationError {
                throw CancellationError()
            } catch CodexAPIError.accountChanged {
                throw CodexAPIError.accountChanged
            } catch {
                try validateLogin()
                onDiagnostic?(operation == "api.limits"
                    ? activeSession?.diagnostic(error: error, operation: operation) ?? SynchronizationDiagnostic(error: error, operation: operation)
                    : SynchronizationDiagnostic(error: error, operation: operation))
                await onFailure?()
                try store.saveAPIFailure(error.localizedDescription, observedAt: requestedAt, validateLogin: validateLogin)
                throw error
            }
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}

enum CodexAPIError: Error, LocalizedError {
    case missingExecutable, timeout, processExited, invalidResponse, oversizedResponse, rpc(Int, message: String? = nil), invalidStatistics
    case accountChanged
    var errorDescription: String? {
        switch self {
        case .missingExecutable: String(localized: "Codex CLI executable not found. Specify the codex path.", bundle: .module)
        case .timeout: String(localized: "The Codex statistics request timed out.", bundle: .module)
        case .processExited: String(localized: "Codex app-server exited before statistics were loaded.", bundle: .module)
        case .invalidResponse: String(localized: "Codex app-server returned an unrecognized protocol response.", bundle: .module)
        case .oversizedResponse: String(localized: "The Codex statistics response exceeds the 4 MiB limit.", bundle: .module)
        case .rpc(let code, _): String(localized: "The Codex statistics API returned error \(code). Existing history was kept.", bundle: .module)
        case .invalidStatistics: String(localized: "Codex returned invalid limit data. No data was written.", bundle: .module)
        case .accountChanged: String(localized: "The Codex account changed during the request. The result was discarded.", bundle: .module)
        }
    }
}

/// Use within one background task; no persistent daemon and no reading or copying auth.json.
final class CodexAPISession {
    private let process: Process
    private let remote: Bool
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var nextID = 0
    private let timeout: TimeInterval
    private var closed = false
    private(set) var lastResponseJSON: String?
    private var lastRequestMethod: String?
    private var durationMilliseconds: Int?

    func diagnostic(error: any Error, operation: String, warning: Bool = false) -> SynchronizationDiagnostic {
        SynchronizationDiagnostic(error: error, operation: operation, warning: warning,
                                  rpcMethod: lastRequestMethod, durationMilliseconds: durationMilliseconds)
    }

    convenience init(executable: URL, codexHome: URL, timeout: TimeInterval = 30) throws {
        try self.init(executable: executable, arguments: ["app-server", "--stdio"],
            environment: ProcessInfo.processInfo.environment.merging(["CODEX_HOME": codexHome.path]) { _, new in new }, timeout: timeout)
    }

    convenience init(executable: URL, arguments: [String], environment: [String: String], timeout: TimeInterval = 30) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        try self.init(process: process, timeout: timeout)
    }

    init(process: Process, timeout: TimeInterval = 30, remote: Bool = false) throws {
        self.process = process
        self.remote = remote
        self.timeout = timeout
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try process.run()
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        do {
            let _: EmptyResult = try request("initialize", params: [
                "clientInfo": ["name": "tokentick", "version": ApplicationInfo.version],
                "capabilities": ["experimentalApi": true]
            ])
            try write(["method": "initialized"])
        } catch { close(); throw error }
    }

    deinit { close() }

    func close() {
        guard !closed else { return }
        closed = true
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        if process.isRunning {
            process.terminate()
            // An unresponsive child process must not block app exit or synchronization cancellation.
            let deadline = ProcessInfo.processInfo.systemUptime + 0.2
            while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline { usleep(10_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            // Foundation reaps the child asynchronously. waitUntilExit can stall when an
            // async caller resumes on a different thread from the one that launched it.
        }
    }

    func request<Result: Decodable>(_ method: String, params: [String: Any] = [:],
                                    captureResponse: Bool = true) throws -> Result {
        // Diagnostics include only the allowlisted method name.
        lastRequestMethod = ["initialize", "account/rateLimits/read", "account/read", "getAuthStatus"].contains(method) ? method : nil
        let startedAt = ProcessInfo.processInfo.systemUptime
        durationMilliseconds = nil
        let operation = (remote ? "ssh.rpc." : "rpc.") + (lastRequestMethod ?? "other")
        do {
            let result: Result = try exchange(method, params: params, captureResponse: captureResponse)
            durationMilliseconds = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
            ActivityLog.record(operation, result: "success", durationMS: durationMilliseconds)
            return result
        } catch {
            durationMilliseconds = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
            let diagnostic = SynchronizationDiagnostic(error: error, operation: operation)
            ActivityLog.record(operation, result: diagnostic.isCancellation ? "cancelled" : "failure",
                               reason: diagnostic.reason, durationMS: durationMilliseconds, code: diagnostic.code)
            throw error
        }
    }

    private func exchange<Result: Decodable>(_ method: String, params: [String: Any], captureResponse: Bool) throws -> Result {
        lastResponseJSON = nil
        nextID += 1
        try write(["id": nextID, "method": method, "params": params])
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            try Task.checkCancellation()
            if let newline = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                guard let header = try? JSONDecoder().decode(Header.self, from: line) else { throw CodexAPIError.invalidResponse }
                guard header.id == nextID else { continue }
                if let error = header.error { throw CodexAPIError.rpc(error.code, message: captureResponse ? error.message : nil) }
                let response: Response<Result>
                do { response = try JSONDecoder().decode(Response<Result>.self, from: line) }
                catch where !captureResponse { throw CodexAPIError.invalidResponse }
                if captureResponse {
                    guard let envelope = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                          let result = envelope["result"] else { throw CodexAPIError.invalidResponse }
                    lastResponseJSON = String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self)
                }
                return response.result
            }
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready < 0 { if errno == EINTR { continue }; throw CodexAPIError.processExited }
            guard ready > 0 else { continue }
            // NSFileHandle waits to fill the buffer; use a single pipe read to respect RPC timeouts.
            var bytes = [UInt8](repeating: 0, count: 65_536)
            let count = Darwin.read(descriptor.fd, &bytes, bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw CodexAPIError.processExited }
            buffer.append(contentsOf: bytes.prefix(count))
            guard buffer.count <= 4 * 1_024 * 1_024 else { throw CodexAPIError.oversizedResponse }
        }
        throw CodexAPIError.timeout
    }

    private func write(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }
    private struct EmptyResult: Decodable {}
    private struct Header: Decodable {
        let id: Int?
        let error: RPCError?
        struct RPCError: Decodable { let code: Int; let message: String? }
    }
    private struct Response<Result: Decodable>: Decodable { let result: Result }
}
