import Foundation
import GRDB

public struct WeeklyCycleUsage: Equatable, Sendable {
    public let local: WeeklyLimitWindow
    public let cloud: UsageSummary?
}

public struct CurrentWeeklyCycle: Hashable, Sendable {
    public let accountID: String
    public let startedAt: Double
    public let resetsAt: Int64
    public let provisionalUntil: Double?
    public var isProvisional: Bool { provisionalUntil != nil }
    fileprivate let lastObservedAt: Double
    fileprivate let lastUsedPercent: Double
}

extension UsageStore {
    /// The caller supplies a live API reset for this account to enable the provisional boundary.
    public func currentWeeklyCycle(accountID: String, resetsAt: Int64, apiConfirmedReset: Int64? = nil,
                                   now: Double = Date().timeIntervalSince1970) -> CurrentWeeklyCycle? {
        let memory = weeklyMemory.withLock { $0 }
        let displayedReset = Double(resetsAt)
        let apiReset = apiConfirmedReset.map(Double.init).flatMap { reset in
            reset > now && abs(reset - displayedReset) <= 60 ? reset : nil
        }
        let resolution = memory.resolvedCycles(provisional: apiReset.map { (accountID, $0, now) })
        if let cycle = resolution.confirmed.first(where: {
            $0.window.account == accountID && abs(Double($0.window.reset) - displayedReset) <= 60 && !$0.early
        }) {
            return CurrentWeeklyCycle(accountID: accountID, startedAt: cycle.start, resetsAt: resetsAt,
                                      provisionalUntil: nil, lastObservedAt: cycle.window.last,
                                      lastUsedPercent: cycle.window.percent)
        }
        guard let apiReset, let candidate = resolution.pending,
              abs(Double(candidate.first.reset) - displayedReset) <= 60,
              let previous = resolution.confirmed.last(where: { $0.window.account == accountID }) else { return nil }
        // After the original deadline, the previous cycle can be archived with its natural end.
        let expiresAt = min(previous.end, apiReset)
        guard now < expiresAt else { return nil }
        return CurrentWeeklyCycle(accountID: accountID, startedAt: candidate.first.last, resetsAt: resetsAt,
                                  provisionalUntil: expiresAt, lastObservedAt: candidate.latest.last,
                                  lastUsedPercent: candidate.latest.percent)
    }

    public func currentWeeklyCycleStart(accountID: String, resetsAt: Int64) -> Double? {
        currentWeeklyCycle(accountID: accountID, resetsAt: resetsAt)?.startedAt
    }

    public func currentWeeklyLimitUsage(accountID: String, resetsAt: Int64) throws -> WeeklyLimitWindow? {
        try currentWeeklyCycleUsage(accountID: accountID, resetsAt: resetsAt, includeCloud: false)?.local
    }

    public func currentWeeklyCycleUsage(accountID: String, resetsAt: Int64, includeCloud: Bool = true) throws -> WeeklyCycleUsage? {
        try Task.checkCancellation()
        guard let cycle = currentWeeklyCycle(accountID: accountID, resetsAt: resetsAt) else { return nil }
        return try currentWeeklyCycleUsage(cycle, includeCloud: includeCloud)
    }

    public func currentWeeklyCycleUsage(_ cycle: CurrentWeeklyCycle, includeCloud: Bool = true) throws -> WeeklyCycleUsage {
        try Task.checkCancellation()
        let accountID = cycle.accountID
        let resetsAt = cycle.resetsAt
        return try pool.read { db in
            try Task.checkCancellation()
            StatisticsSQL.prepare(db, timezone: .gmt)
            // Match history's turn attribution, including responses that arrive after their turn's cycle.
            let row = try Row.fetchOne(db, sql: """
                WITH turns AS MATERIALIZED (
                    SELECT turn_key,MIN(turn_started_at) AS started FROM usage
                    WHERE turn_key IS NOT NULL GROUP BY turn_key
                )
                SELECT COUNT(*) AS requests,COALESCE(SUM(u.total_tokens),0) AS tokens,
                    CASE WHEN COUNT(*)=COUNT(u.amount) THEN SUM(u.amount) END AS amount,
                    SUM(tokentick_known_amount(u.input_amount,u.output_amount,u.cache_read_amount,u.cache_write_amount,u.amount)) AS known,
                    SUM(tokentick_known_amount(u.api_input_amount,u.api_output_amount,u.api_cache_read_amount,u.api_cache_write_amount,u.api_amount)) AS api_known_amount
                FROM usage u LEFT JOIN turns t ON t.turn_key=u.turn_key
                WHERE u.source='local' AND u.account_id=?
                    AND COALESCE(t.started,u.occurred_at)>=? AND COALESCE(t.started,u.occurred_at)<?
                """, arguments: [accountID,cycle.startedAt,resetsAt])!
            try Task.checkCancellation()
            let window = WeeklyLimitWindow(id: "current:" + accountID, accountID: accountID, limitID: "codex",
                startedAtInferred: cycle.startedAt, scheduledResetAt: resetsAt,
                lastObservedAt: cycle.lastObservedAt, lastUsedPercent: cycle.lastUsedPercent,
                resetKind: "natural", endsAt: Double(resetsAt), totalTokens: row["tokens"],
                amountNanoUSD: row["amount"], knownAmountNanoUSD: row["known"],
                apiKnownAmountNanoUSD: row["api_known_amount"], requestCount: row["requests"])
            let cloud = includeCloud
                ? try Self.readCloudCycleUsage(accountID: accountID, from: cycle.startedAt, before: Double(resetsAt), db: db)
                : nil
            return WeeklyCycleUsage(local: window, cloud: cloud)
        }
    }

    public func weeklyCycleCloudUsage(accountID: String, from: Double, before: Double) throws -> UsageSummary? {
        try pool.read { try Self.readCloudCycleUsage(accountID: accountID, from: from, before: before, db: $0) }
    }

    public func weeklyLimitHistory(_ query: LimitQuery = LimitQuery()) throws -> WeeklyLimitHistory {
        try UsageQuery(fromDate: query.fromDate, throughDate: query.throughDate, limit: query.limit, offset: query.offset).validate()
        let identifier = try query.timezone ?? statisticsTimezone()
        guard let timezone = TimeZone(identifier: identifier) else { throw UsageQueryError.invalidTimezone }
        let from = try query.boundary(query.fromDate, afterDay: false, timezone: timezone)
        let until = try query.boundary(query.throughDate, afterDay: true, timezone: timezone)
        return try pool.read { db in
            var clauses = ["1"]
            var arguments: StatementArguments = ["limit": query.limit + 1, "offset": query.offset]
            if let from { clauses.append("started_at >= :from"); arguments += ["from": from] }
            if let until { clauses.append("started_at < :until"); arguments += ["until": until] }
            if let id = query.limitID { clauses.append("limit_id = :bucket"); arguments += ["bucket": id] }
            switch query.account {
            case .all: break
            case .unknown: clauses.append("account_id IS NULL")
            case .account(let id): clauses.append("account_id = :account"); arguments += ["account": id]
            }
            let rows = try Row.fetchAll(db, sql: """
                SELECT * FROM weekly_limit_cycles WHERE \(clauses.joined(separator: " AND "))
                ORDER BY started_at DESC,id LIMIT :limit OFFSET :offset
                """, arguments: arguments)
            let windows = rows.prefix(query.limit).map(Self.weeklyLimitWindow)
            return WeeklyLimitHistory(timezone: identifier, rows: windows, hasMore: rows.count > query.limit)
        }
    }

    private static func weeklyLimitWindow(from row: Row) -> WeeklyLimitWindow {
        WeeklyLimitWindow(id: row["id"], accountID: row["account_id"], limitID: row["limit_id"],
            startedAtInferred: row["started_at"], scheduledResetAt: row["scheduled_reset_at"],
            lastObservedAt: row["last_observed_at"], lastUsedPercent: row["last_used_percent"],
            resetKind: row["reset_kind"], endsAt: row["ended_at"], totalTokens: row["total_tokens"],
            amountNanoUSD: row["amount"], knownAmountNanoUSD: row["known_amount"],
            apiKnownAmountNanoUSD: row["api_known_amount"], requestCount: row["request_count"])
    }
}
