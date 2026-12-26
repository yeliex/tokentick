import Foundation
import GRDB

extension UsageStore {
    /// Read only the current page's statistical evidence; resolve titles, projects, and paths from current metadata.
    public func usageRecords(_ query: UsageQuery = UsageQuery(), scope: UsageRecordScope = .all) throws -> UsageRecordPage {
        try query.validate()
        if case .day(let date?) = scope { try UsageQuery(fromDate: date).validate() }
        let identifier = try query.timezone ?? statisticsTimezone()
        guard let timezone = TimeZone(identifier: identifier) else { throw UsageQueryError.invalidTimezone }
        return try pool.read { db in
            StatisticsSQL.prepare(db, timezone: timezone)
            var arguments: StatementArguments = ["timezone": timezone.identifier, "limit": query.limit + 1, "offset": query.offset]
            let shared = UsageFiltersSQL(query.filters)
            arguments += shared.arguments
            var filters = [shared.predicate]
            switch query.account {
            case .all: break
            case .unknown: filters.append("u.account_id IS NULL")
            case .account(let id): filters.append("u.account_id = :account"); arguments += ["account": id]
            }
            switch scope {
            case .all: break
            case .thread(let id): filters.append("u.thread_id IS :scope"); arguments += ["scope": id]
            case .project(let name): filters.append("t.project_name IS :scope"); arguments += ["scope": name]
            case .model(let model): filters.append("u.model IS :scope"); arguments += ["scope": model]
            case .day(let date): filters.append("statistical_date IS :scope"); arguments += ["scope": date]
            }
            if let from = query.fromDate { filters.append("statistical_date >= :from"); arguments += ["from": from] }
            if let through = query.throughDate { filters.append("statistical_date <= :through"); arguments += ["through": through] }
            let order = switch query.sort {
            case .automatic: "occurred_at DESC, id DESC"
            case .tokens: "total_tokens DESC, id DESC"
            case .amount: "known_amount DESC, id DESC"
            case .name: "sort_title COLLATE NOCASE ASC, id DESC"
            }
            let columns = """
                u.id, u.device, u.account_id, u.occurred_at, u.usage_date, u.model, u.source, u.amount,
                NULLIF(\(StatisticsSQL.dayExpression), 'unknown') AS statistical_date
                """
            // Order the UNION directly so SQLite can merge the time index with the hourly rows.
            let rows = try Row.fetchAll(db, sql: """
                WITH page AS (
                    SELECT \(columns), u.total_tokens, \(StatisticsSQL.factAmounts),
                        t.title, t.project_name, t.parent_thread_id, p.title AS parent_title, t.agent_nickname,
                        COALESCE(p.title,t.title,u.thread_id) AS sort_title, u.pricing_tier,
                        NULL AS skydive_seconds, 0 AS skydive_estimated
                    FROM usage u LEFT JOIN threads t ON t.thread_id = u.thread_id AND t.device = u.device
                    LEFT JOIN threads p ON p.thread_id=t.parent_thread_id AND p.device=t.device
                    WHERE \(filters.joined(separator: " AND "))
                    UNION ALL
                    SELECT \(columns), 0, u.amount, NULL, u.model, NULL, NULL, NULL, NULL, u.model, u.speed, u.seconds, u.estimated
                    FROM (\(SkydiveSQL.usage)) u LEFT JOIN threads t ON t.thread_id = u.thread_id AND t.device = u.device
                    WHERE \(filters.joined(separator: " AND "))
                    ORDER BY \(order) LIMIT :limit OFFSET :offset
                )
                SELECT r.*, u.thread_id, u.turn_id, u.response_id, u.source_ordinal, u.hour, u.minute,
                    u.tier, u.is_long_context, u.input_tokens, u.output_tokens, u.cache_read_tokens,
                    u.cache_write_tokens, u.reasoning_tokens, u.input_price, u.output_price, u.cache_read_price,
                    u.cache_write_price, u.input_amount, u.output_amount, u.cache_read_amount, u.cache_write_amount,
                    u.api_amount, u.rollout_id, u.source_line, u.reasoning_effort, u.pricing_source,
                    COALESCE(u.billing_mode,'plan') AS billing_mode, COALESCE(u.is_context_compaction,0) AS is_context_compaction,
                    f.file_name, f.current_path,
                    CASE WHEN r.skydive_seconds IS NOT NULL THEN (
                        SELECT json_group_array(json_object('id',task_id,'created',created,'lastActivity',last_activity)
                                                ORDER BY created,task_id)
                        FROM skydive_tasks WHERE device=r.device AND account_id IS r.account_id
                          AND created>=r.occurred_at AND created<r.occurred_at+3600
                    ) END AS skydive_tasks
                FROM page r LEFT JOIN usage u ON u.id = r.id
                LEFT JOIN scan_files f ON f.rollout_id = u.rollout_id AND f.device = u.device
                ORDER BY \(order)
                """, arguments: arguments)
            let records = try rows.prefix(query.limit).map(UsageRecord.init(row:))
            let hasMore = rows.count > query.limit
            // An active hour can change between showing the daily list and opening its details.
            var daySummary: UsageSummary?
            if scope == .all, let boundary = query.filters.throughRecordID, boundary < 0 {
                if query.offset > 0 || hasMore {
                    var daily = query
                    daily.grouping = .total
                    daily.offset = 0
                    daySummary = try Self.readUsageReport(daily, timezone: timezone, db: db).rows.first
                } else if !records.isEmpty {
                    daySummary = .combining(records.map(UsageSummary.init(skydiveHour:)))
                }
            }
            return UsageRecordPage(timezone: timezone.identifier, rows: records, hasMore: hasMore, skydiveDaySummary: daySummary)
        }
    }
}

private extension UsageSummary {
    init(skydiveHour hour: UsageRecord) {
        let amount = hour.amountNanoUSD
        let unpriced = amount == nil ? 1 : 0
        self.init(group: nil, records: 0, totalTokens: 0, inputTokens: nil, outputTokens: nil,
            cachedInputTokens: nil, cacheWriteInputTokens: nil, reasoningOutputTokens: nil,
            knownAmountNanoUSD: amount, apiKnownAmountNanoUSD: amount, apiUnpricedRecords: unpriced,
            inputAmountNanoUSD: nil, outputAmountNanoUSD: nil, cacheReadAmountNanoUSD: nil, cacheWriteAmountNanoUSD: nil,
            completeAmountNanoUSD: amount, unpricedTokens: 0, unpricedRecords: unpriced, unattributedTokens: 0,
            skydiveSeconds: hour.skydiveSeconds, skydiveEstimatedSeconds: hour.skydiveEstimated ? hour.skydiveSeconds : 0)
    }
}
