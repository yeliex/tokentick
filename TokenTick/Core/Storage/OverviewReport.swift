import Foundation
import GRDB

public enum OverviewPeriod: String, CaseIterable, Sendable, Identifiable {
    case day, week, month, quarter, year, all
    public var id: Self { self }
    public var days: Int? {
        switch self { case .day: 1; case .week: 7; case .month: 30; case .quarter: 90; case .year: 365; case .all: nil }
    }
    public func query(now: Date, timezone: String) -> UsageQuery {
        var query = UsageQuery(grouping: .total, timezone: timezone)
        if let days {
            if self == .day {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = TimeZone(identifier: timezone) ?? .gmt
                query.filters.occurredFrom = calendar.startOfDay(for: now).timeIntervalSince1970
            } else {
                query.filters.occurredFrom = now.timeIntervalSince1970 - Double(days) * 86400
            }
            query.filters.occurredBefore = now.timeIntervalSince1970
        }
        return query
    }
}

public struct OverviewTrendPoint: Sendable, Identifiable, Equatable {
    public var id: Date { date }
    public let date: Date
    public let summary: UsageSummary
}

public struct OverviewConversation: Sendable, Identifiable, Equatable {
    public var id: String { thread.id }
    public let thread: ThreadInfo
    public let summary: UsageSummary
}

public struct OverviewUsageShare: Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let tokens: Int64
    public let amount: Int64?
    public let apiAmount: Int64?
    public init(name: String, tokens: Int64, amount: Int64?, apiAmount: Int64?) {
        self.name = name; self.tokens = tokens; self.amount = amount; self.apiAmount = apiAmount
    }
}

public struct OverviewReport: Sendable {
    public enum Sections: Int, Sendable, Hashable {
        case total, trend, all
    }

    public let query: UsageQuery
    public let total: UsageSummary?
    public let models: [UsageSummary]
    public let modes: [OverviewUsageShare]
    public let apiModes: [OverviewUsageShare]
    public let efforts: [OverviewUsageShare]
    public let trend: [OverviewTrendPoint]
    public let conversations: [OverviewConversation]
    public let unknownDateTokens: Int64
    public let hourly: Bool
    public let source: UsageSourceScope

    init(query: UsageQuery, total: UsageSummary?, models: [UsageSummary], modes: [OverviewUsageShare],
         apiModes: [OverviewUsageShare], efforts: [OverviewUsageShare], trend: [OverviewTrendPoint],
         conversations: [OverviewConversation], unknownDateTokens: Int64, hourly: Bool, source: UsageSourceScope = .local) {
        self.query = query; self.total = total; self.models = models; self.modes = modes; self.apiModes = apiModes
        self.efforts = efforts; self.trend = trend; self.conversations = conversations
        self.unknownDateTokens = unknownDateTokens; self.hourly = hourly; self.source = source
    }

    /// A changing rolling endpoint does not necessarily change displayed content.
    public func hasSameContent(as other: Self) -> Bool {
        total == other.total && models == other.models && modes == other.modes && apiModes == other.apiModes && efforts == other.efforts && trend == other.trend
            && conversations == other.conversations && unknownDateTokens == other.unknownDateTokens
            && source == other.source && hourly == other.hourly && query.timezone == other.query.timezone
            && query.filters.device == other.query.filters.device
    }
}

extension UsageStore {
    public func overviewReport(period: OverviewPeriod, query: UsageQuery, sections: OverviewReport.Sections,
                               source: UsageSourceScope) throws -> OverviewReport {
        guard let identifier = query.timezone, let timezone = TimeZone(identifier: identifier) else { throw UsageQueryError.invalidTimezone }
        try query.validate()
        return try pool.read { db in
            try Self.readOverviewReport(period: period, query: query, sections: sections, source: source, timezone: timezone, db: db)
        }
    }

    private static func readOverviewReport(period: OverviewPeriod, query: UsageQuery, sections: OverviewReport.Sections,
                                           source: UsageSourceScope, timezone: TimeZone, db: Database) throws -> OverviewReport {
        let local = source == .cloud ? nil : try readLocalOverview(period: period, query: query, sections: sections, timezone: timezone, db: db)
        if let local, source == .local { return local }
        let cloud = try readCloudUsage(query: query, allowOverlap: source == .cloud, db: db)
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timezone
        var models = Dictionary((local?.models ?? []).map { ($0.group, $0) }, uniquingKeysWith: { a, _ in a })
        var trend = Dictionary((local?.trend ?? []).map { ($0.date, $0.summary) }, uniquingKeysWith: { a, _ in a })
        var total = local?.total
        for (date, row) in cloud {
            total = UsageSummary.addingCloud(row, to: total, group: nil)
            if sections == .all, let model = row.model, row.tokens != nil || row.amountNanoUSD != nil {
                models[model] = UsageSummary.addingCloud(row, to: models[model], group: model)
            }
            if sections != .total {
                let bucket: Date
                switch period {
                case .all: bucket = calendar.dateInterval(of: .month, for: date)?.start ?? date
                case .year: bucket = calendar.dateInterval(of: .weekOfYear, for: date)?.start ?? date
                default: bucket = calendar.startOfDay(for: date)
                }
                trend[bucket] = UsageSummary.addingCloud(row, to: trend[bucket], group: trend[bucket]?.group)
            }
        }
        return OverviewReport(query: query, total: total,
            models: models.values.sorted {
                if $0.totalTokens != $1.totalTokens { return $0.totalTokens > $1.totalTokens }
                return ($0.group ?? "") < ($1.group ?? "")
            }, modes: local?.modes ?? [], apiModes: local?.apiModes ?? [], efforts: local?.efforts ?? [],
            trend: trend.keys.sorted().compactMap { date in trend[date].map { OverviewTrendPoint(date: date, summary: $0) } },
            conversations: local?.conversations ?? [], unknownDateTokens: local?.unknownDateTokens ?? 0,
            hourly: local?.hourly ?? false, source: source)
    }

    /// Read overview sections in one snapshot so concurrent syncs cannot produce inconsistent totals and charts.
    public func overviewReport(period: OverviewPeriod, now: Date, timezone identifier: String, device: UsageValueFilter = .all, account: UsageAccountScope = .all) throws -> OverviewReport {
        var query = period.query(now: now, timezone: identifier)
        query.filters.device = device
        query.account = account
        return try overviewReport(period: period, query: query)
    }

    public func overviewReport(period: OverviewPeriod, query: UsageQuery, sections: OverviewReport.Sections = .all) throws -> OverviewReport {
        try overviewReport(period: period, query: query, sections: sections, source: .local)
    }

    private static func readLocalOverview(period: OverviewPeriod, query: UsageQuery, sections: OverviewReport.Sections,
                                          timezone: TimeZone, db: Database) throws -> OverviewReport {
        StatisticsSQL.prepare(db, timezone: timezone)
        let total = try Self.readUsageReport(query, timezone: timezone, db: db)
        if sections == .total {
            return OverviewReport(query: query, total: total.rows.first, models: [], modes: [], apiModes: [], efforts: [],
                                  trend: [], conversations: [], unknownDateTokens: total.unknownDateTokens, hourly: false)
        }
        var grouped = query
        grouped.limit = 10_000
        grouped.grouping = .day; grouped.sort = .automatic
        let day = StatisticsSQL.dayExpression
        let expression: String? = period == .all
            ? "CASE WHEN (\(day)) = 'unknown' THEN 'unknown' ELSE substr((\(day)), 1, 7) || '-01' END"
            : period == .year ? "CASE WHEN (\(day)) = 'unknown' THEN 'unknown' ELSE date((\(day)), '-6 days', 'weekday 1') END" : nil
        let chart = try Self.readUsageReport(grouped, timezone: timezone, db: db, dateExpression: expression)
        let style = Date.ISO8601FormatStyle(timeZone: timezone).year().month().day().dateSeparator(.dash)
        let trend = chart.rows.compactMap { row -> OverviewTrendPoint? in
            guard let group = row.group else { return nil }
            let date = try? style.parse(group)
            return date.map { OverviewTrendPoint(date: $0, summary: row) }
        }.sorted { $0.date < $1.date }
        if sections == .trend {
            return OverviewReport(query: query, total: total.rows.first, models: [], modes: [], apiModes: [], efforts: [],
                                  trend: trend, conversations: [], unknownDateTokens: total.unknownDateTokens, hourly: false)
        }
        grouped.grouping = .model; grouped.sort = .tokens
        let models = try Self.readUsageReport(grouped, timezone: timezone, db: db).rows
        let filters = UsageFiltersSQL(query.filters)
        var predicate = filters.predicate
        var arguments = filters.arguments
        switch query.account {
        case .all: break
        case .unknown: predicate += " AND u.account_id IS NULL"
        case .account(let id):
            predicate += " AND u.account_id = :overview_account"
            arguments += ["overview_account": id]
        }
        func modeExpression(contextColumn: String) -> String {
            """
            CASE WHEN COALESCE(u.pricing_tier,u.tier) = 'ultrafast' THEN CASE WHEN \(contextColumn) = 1 THEN 'ultrafast_long_context' ELSE 'ultrafast' END
                WHEN COALESCE(u.pricing_tier,u.tier) = 'fast'
                    THEN CASE WHEN \(contextColumn) = 1 THEN 'fast_long_context' ELSE 'fast' END
                WHEN COALESCE(u.pricing_tier,u.tier) = 'flex'
                    THEN CASE WHEN \(contextColumn) = 1 THEN 'flex_long_context' ELSE 'flex' END
                WHEN \(contextColumn) IS NULL THEN 'unknown'
                WHEN \(contextColumn) = 1 THEN 'long_context' ELSE 'standard' END
            """
        }
        let effortExpression = """
            CASE WHEN u.is_context_compaction=1 THEN 'context_compaction'
                ELSE COALESCE(NULLIF(u.reasoning_effort, ''), 'unknown') END
            """
        func shares(_ expression: String) throws -> [OverviewUsageShare] {
            try Task.checkCancellation()
            return try Row.fetchAll(db, sql: """
                SELECT \(expression) AS name, SUM(u.total_tokens) AS tokens,
                    SUM(tokentick_known_amount(u.input_amount, u.output_amount, u.cache_read_amount, u.cache_write_amount, u.amount)) AS amount,
                    SUM(tokentick_known_amount(u.api_input_amount, u.api_output_amount, u.api_cache_read_amount, u.api_cache_write_amount, u.api_amount)) AS api_amount
                FROM usage u LEFT JOIN threads t ON t.thread_id = u.thread_id AND t.device = u.device
                WHERE (u.source = 'local' OR u.thread_id IS NOT NULL) AND (\(predicate))
                GROUP BY name ORDER BY tokens DESC, name ASC
                """, arguments: arguments).map { OverviewUsageShare(name: $0["name"], tokens: $0["tokens"], amount: $0["amount"], apiAmount: $0["api_amount"]) }
        }
        let modes = try shares(modeExpression(contextColumn: "u.is_long_context"))
        let apiModes = try shares(modeExpression(contextColumn: "u.api_is_long_context"))
        let efforts = try shares(effortExpression)
        let recent = try Row.fetchAll(db, sql: """
            SELECT u.thread_id, t.title, t.project_name, t.parent_thread_id, p.title AS parent_title, t.agent_nickname,
                MAX(u.occurred_at) AS last_active
            FROM usage u LEFT JOIN threads t ON t.thread_id = u.thread_id AND t.device = u.device
            LEFT JOIN threads p ON p.thread_id=t.parent_thread_id AND p.device=t.device
            WHERE u.thread_id IS NOT NULL AND u.occurred_at IS NOT NULL AND (\(predicate))
            GROUP BY u.thread_id ORDER BY last_active DESC, u.thread_id ASC LIMIT 10
            """, arguments: arguments)
        let conversations = try recent.map { row in
            let id: String = row["thread_id"]
            let summary = try Self.readUsageReport(query.focused(on: .thread, value: id), timezone: timezone, db: db).rows
            return summary.first.map { OverviewConversation(thread: ThreadInfo(id: id, title: row["title"],
                projectName: row["project_name"], lastActiveAt: row["last_active"], parentThreadID: row["parent_thread_id"],
                parentTitle: row["parent_title"], agentNickname: row["agent_nickname"]), summary: $0) }
        }.compactMap { $0 }
        return OverviewReport(query: query, total: total.rows.first, models: models, modes: modes, apiModes: apiModes, efforts: efforts, trend: trend,
            conversations: conversations, unknownDateTokens: total.unknownDateTokens, hourly: false)
    }
}
