import Foundation

struct DeviceAccount: Codable, Sendable {
    let id: String?
    let email: String?

    static func read(session: CodexAPISession) throws -> Self {
        let limits: CodexRateLimits = try session.request("account/rateLimits/read")
        let profile: CodexAccountResponse? = try? session.request("account/read", params: ["refreshToken": false])
        try Task.checkCancellation()
        let email = profile?.account?.email?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self(id: limits.accountId.flatMap { $0.isEmpty ? nil : $0 },
                    email: email.flatMap { $0.isEmpty ? nil : $0 })
    }

    static func read(root: URL, executable: URL? = nil) throws -> Self {
        let executables = try CodexAPIClient.resolveExecutables(explicit: executable)
        let session = try CodexAPIClient.openSession(executables: executables, codexHome: root)
        defer { session.close() }
        return try read(session: session)
    }
}
