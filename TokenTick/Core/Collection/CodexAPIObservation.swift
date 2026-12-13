import Foundation

struct CodexRateLimits: Codable, Sendable {
    let accountId: String?
    let rateLimits: Snapshot
    let rateLimitsByLimitId: [String: Snapshot]?
    var accountID: String? { accountId.flatMap { $0.isEmpty ? nil : $0 } }
    struct Snapshot: Codable, Sendable {
        let limitId: String?
        let limitName: String?
        let planType: String?
        let primary: Window?
        let secondary: Window?
    }
    struct Window: Codable, Sendable {
        let usedPercent: Double
        let windowDurationMins: Int64?
        let resetsAt: Int64?
    }
}

struct CodexAccountResponse: Decodable, Sendable {
    let account: Account?
    let workspaceRouting: WorkspaceRouting?
    struct Account: Decodable, Sendable {
        let type: String
        let email: String?
    }
    struct WorkspaceRouting: Decodable, Sendable {
        let chatgptAccountId: String?
    }
    var accountID: String? { workspaceRouting?.chatgptAccountId.flatMap { $0.isEmpty ? nil : $0 } }

    var subscriptionEmail: String? {
        guard account?.type == "chatgpt",
              let email = account?.email?.trimmingCharacters(in: .whitespacesAndNewlines),
              !email.isEmpty else { return nil }
        return email
    }
}

public struct APISyncReport: Codable, Sendable {
    public let accountID: String?
    public let observedAt: Double?
    public let accountAvailable: Bool
    public let savedWindows: Int
    public let skippedWindows: Int
    public let issue: String?
    public var accountEmail: String? = nil
    public var currentLimits: CurrentLimitSnapshot? = nil

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(accountID, forKey: .accountID)
        try values.encode(accountEmail, forKey: .accountEmail)
        try values.encode(observedAt, forKey: .observedAt)
        try values.encode(accountAvailable, forKey: .accountAvailable)
        try values.encode(savedWindows, forKey: .savedWindows)
        try values.encode(skippedWindows, forKey: .skippedWindows)
        try values.encode(issue, forKey: .issue)
    }
}
