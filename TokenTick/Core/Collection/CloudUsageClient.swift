import Foundation

public enum CloudUsageClient {
    private static let utcDay = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day().dateSeparator(.dash)
    private static let userAgent = "\(ApplicationInfo.name)/\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ApplicationInfo.version)"

    public struct Batch: Sendable {
        public let days: [CloudUsageDay]
        public let through: String
    }

    /// A bounded inclusive UTC range. Revisit the two preceding dates to pick up revisions.
    public static func requestRange(now: Date, previous: CloudUsageSyncPosition?) -> ClosedRange<String> {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        let today = utc.startOfDay(for: now)
        let anchor = previous.map { snapshot in
            (try? utcDay.parse(snapshot.through)) ?? utc.startOfDay(for: snapshot.fetchedAt)
        } ?? today
        let start = min(today, anchor.addingTimeInterval(Double(previous == nil ? -29 : -2) * 86400))
        let end = min(today, start.addingTimeInterval(29 * 86400))
        return start.formatted(utcDay)...end.formatted(utcDay)
    }

    public static func fetch(executable: URL? = nil, codexHome: URL, accountID: String,
                             dates: ClosedRange<String>,
                             onDiagnostic: (@Sendable (SynchronizationDiagnostic) -> Void)? = nil) async throws -> Batch {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        return try await fetch(executable: executable, codexHome: codexHome, accountID: accountID,
                               dates: dates, session: session, onDiagnostic: onDiagnostic)
    }

    static func fetch(executable: URL?, codexHome: URL, accountID: String,
                      dates: ClosedRange<String>, session: URLSession,
                      onDiagnostic: (@Sendable (SynchronizationDiagnostic) -> Void)? = nil) async throws -> Batch {
        let task = ActivityLog.detached(priority: .utility) {
            let codex: CodexAPISession
            let token: String
            do {
                try Task.checkCancellation()
                let executables = try CodexAPIClient.resolveExecutables(explicit: executable)
                codex = try CodexAPIClient.openSession(executables: executables, codexHome: codexHome)
                try Task.checkCancellation()
                token = try accessToken(codex: codex, accountID: accountID)
            } catch {
                if !Task.isCancelled && !(error is CancellationError) {
                    let api = (error as? CodexAPIError).map { SynchronizationDiagnostic(error: $0, operation: "cloud_usage.auth") }
                    let reason = api?.reason ?? failureReason(error)
                    ActivityLog.record("cloud_usage.auth", result: "failure", reason: reason, code: api?.code)
                    onDiagnostic?(SynchronizationDiagnostic(operation: "cloud_usage.auth", reason: reason, code: api?.code))
                }
                throw error
            }
            defer { codex.close() }
            return try await readReports(dates: dates, accountID: accountID, token: token,
                                         session: session, onDiagnostic: onDiagnostic)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private static func readReports(dates: ClosedRange<String>, accountID: String, token: String,
                                    session: URLSession, onDiagnostic: (@Sendable (SynchronizationDiagnostic) -> Void)?) async throws -> Batch {
        let activity = try await readReport(.activity, dates: dates, accountID: accountID, token: token,
                                            session: session, onDiagnostic: onDiagnostic) { data in
            try JSONDecoder().decode(CloudActivityResponse.self, from: data)
        }
        let reports: [CloudUsageDay]
        if activity.hasRelevantUsage(in: dates) {
            reports = try await readReport(.attribution, dates: dates, accountID: accountID, token: token,
                                           session: session, onDiagnostic: onDiagnostic) { data in
                try CloudUsageDay.decodeReports(accountID: accountID, activity: activity, attribution: data)
            }
        } else {
            ActivityLog.record(Report.attribution.operation, result: "skipped", reason: "no_relevant_usage")
            do { reports = try CloudUsageDay.decodeReports(accountID: accountID, activity: activity, attribution: nil) }
            catch {
                ActivityLog.record("cloud_usage.decode", result: "failure", reason: "invalid_response")
                onDiagnostic?(SynchronizationDiagnostic(operation: "cloud_usage.decode", reason: "invalid_response"))
                throw FetchError.invalidResponse
            }
        }
        return Batch(days: reports.filter { dates.contains($0.date) }, through: dates.upperBound)
    }

    private static func accessToken(codex: CodexAPISession, accountID: String) throws -> String {
        let auth: AuthStatus = try codex.request("getAuthStatus",
            params: ["includeToken": true, "refreshToken": false], captureResponse: false)
        guard auth.authMethod == "chatgpt", let token = auth.authToken, !token.isEmpty else {
            throw FetchError.missingChatGPTLogin
        }
        // Bind the credential to the selected account before asking the backend to authenticate it.
        guard tokenAccountID(token) == accountID else { throw FetchError.unexpectedAccount }
        return token
    }

    private static func tokenAccountID(_ token: String) -> String? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload.append(String(repeating: "=", count: (4 - payload.count % 4) % 4))
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONDecoder().decode(TokenClaims.self, from: data) else { return nil }
        return claims.auth?.chatgpt_account_id
    }

    private static func readReport<Value>(_ report: Report, dates: ClosedRange<String>, accountID: String,
                                          token: String, session: URLSession,
                                          onDiagnostic: (@Sendable (SynchronizationDiagnostic) -> Void)?,
                                          decode: (Data) throws -> Value) async throws -> Value {
        let start = ProcessInfo.processInfo.systemUptime
        var status: Int?
        do {
            let data = try await download(report, dates: dates, accountID: accountID, token: token,
                                          session: session, status: &status)
            let value: Value
            do { value = try decode(data) } catch { throw FetchError.invalidResponse }
            ActivityLog.record(report.operation, result: "success",
                               durationMS: Int((ProcessInfo.processInfo.systemUptime - start) * 1_000), code: status)
            return value
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
            let reason = failureReason(error)
            let code = (error as? URLError)?.errorCode ?? status
            ActivityLog.record(report.operation, result: cancelled ? "cancelled" : "failure", reason: cancelled ? nil : reason,
                               durationMS: Int((ProcessInfo.processInfo.systemUptime - start) * 1_000), code: code)
            if !cancelled {
                onDiagnostic?(SynchronizationDiagnostic(operation: report.operation, reason: reason, code: code))
            }
            throw error
        }
    }

    private static func download(_ report: Report, dates: ClosedRange<String>, accountID: String,
                                 token: String, session: URLSession, status: inout Int?) async throws -> Data {
        try Task.checkCancellation()
        var endpoint = URLComponents()
        endpoint.scheme = "https"
        endpoint.host = "chatgpt.com"
        endpoint.path = "/backend-api/wham/\(report.rawValue)"
        endpoint.queryItems = [URLQueryItem(name: "start_date", value: dates.lowerBound),
                               URLQueryItem(name: "end_date", value: dates.upperBound),
                               URLQueryItem(name: "group_by", value: "day")]
        if report == .activity { endpoint.queryItems?.append(URLQueryItem(name: "workspace_user", value: "true")) }
        guard let url = endpoint.url else { throw FetchError.invalidResponse }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        if report == .attribution { request.setValue("1", forHTTPHeaderField: "x-openai-codex-usage-categories") }
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirects())
        guard let http = response as? HTTPURLResponse else { throw FetchError.invalidResponse }
        status = http.statusCode
        guard http.statusCode == 200 else { throw FetchError.httpStatus(http.statusCode) }
        let maximum = 32 * 1024 * 1024
        guard response.expectedContentLength <= maximum else { throw FetchError.responseTooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximum else { throw FetchError.responseTooLarge }
            data.append(byte)
        }
        return data
    }

    private enum Report: String {
        case activity = "analytics/daily-workspace-usage-counts"
        case attribution = "usage/daily-token-usage-breakdown"

        var operation: String {
            switch self {
            case .activity: "cloud_usage.daily_workspace_usage_counts"
            case .attribution: "cloud_usage.daily_token_usage_breakdown"
            }
        }
    }

    private static func failureReason(_ error: any Error) -> String {
        switch error {
        case FetchError.missingChatGPTLogin: "missing_chatgpt_login"
        case FetchError.unexpectedAccount: "unexpected_account"
        case FetchError.invalidResponse: "invalid_response"
        case FetchError.httpStatus: "http_status"
        case FetchError.responseTooLarge: "response_too_large"
        case is URLError: "network_error"
        default: "operation_failed"
        }
    }

    private struct AuthStatus: Decodable {
        let authMethod: String?
        let authToken: String?
    }

    private struct TokenClaims: Decodable {
        let auth: Auth?
        enum CodingKeys: String, CodingKey { case auth = "https://api.openai.com/auth" }
        struct Auth: Decodable { let chatgpt_account_id: String? }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    enum FetchError: LocalizedError {
        case missingChatGPTLogin, unexpectedAccount, invalidResponse, httpStatus(Int), responseTooLarge

        var errorDescription: String? {
            switch self {
            case .missingChatGPTLogin: String(localized: "Cloud usage requires a ChatGPT login managed by Codex.", bundle: .module)
            case .unexpectedAccount: String(localized: "The Codex login and the cloud usage account do not match.", bundle: .module)
            case .invalidResponse: String(localized: "The cloud usage endpoint returned an invalid response.", bundle: .module)
            case .httpStatus(let status): String(localized: "The cloud usage request failed (HTTP \(status)).", bundle: .module)
            case .responseTooLarge: String(localized: "The cloud usage response exceeded 32 MiB.", bundle: .module)
            }
        }
    }

    #if DEBUG
    /// Reads a fixture placed in the caller's isolated preview data directory.
    public static func readPreview(directory: URL) throws -> [CloudUsageDay]? {
        let fixtureURL = directory.appendingPathComponent("cloud-preview.json")
        let data: Data
        do {
            data = try Data(contentsOf: fixtureURL)
        } catch {
            let fileError = error as NSError
            guard fileError.domain == NSCocoaErrorDomain,
                  fileError.code == CocoaError.fileReadNoSuchFile.rawValue else { throw error }
            return nil
        }

        return try decodePreview(data)
    }

    private static func decodePreview(_ data: Data) throws -> [CloudUsageDay] {
        guard let fixture = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accountID = fixture["accountID"] as? String, !accountID.isEmpty,
              let activity = fixture["activity"] as? [String: Any],
              let attribution = fixture["attribution"] as? [String: Any] else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription:
                "Cloud usage requires an account identifier and two daily reports."))
        }
        return try CloudUsageDay.decodeReports(accountID: accountID,
            activity: JSONSerialization.data(withJSONObject: activity),
            attribution: JSONSerialization.data(withJSONObject: attribution))
    }
    #endif
}
