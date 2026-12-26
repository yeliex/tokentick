import Foundation
import GRDB

extension UsageStore {
    public func usageSummaries(grouping: UsageGrouping = .day, limit: Int = 100) throws -> [UsageSummary] {
        try usageReport(UsageQuery(grouping: grouping, limit: limit)).rows
    }

    /// Return paginated summaries; rebuild stale caches without loading all historical records into the caller.
    public func usageReport(_ query: UsageQuery = UsageQuery()) throws -> UsageReport {
        let start = ProcessInfo.processInfo.systemUptime
        var source = query.filters.isEmpty ? "unfiltered" : "filtered"
        try query.validate()
        let identifier = try query.timezone ?? statisticsTimezone()
        guard let timezone = TimeZone(identifier: identifier) else { throw UsageQueryError.invalidTimezone }
        if try query.filters.isEmpty && !pool.read({ try Self.statisticsAreCurrent($0, timezone: timezone.identifier) }) {
            do {
                let statistics = try rebuildStatistics(timezone: timezone, onlyIfNeeded: true, nonBlocking: true)
                if statistics.rebuilt { source = "rebuild" }
            } catch FileWriteLock.LockError.busy {
                // Read committed facts while the scanner holds the process lock instead of blocking the UI for the full scan.
                source = "busy_writer"
            }
        }
        let report = try pool.read { try Self.readUsageReport(query, timezone: timezone, db: $0) }
        let elapsed = Int((ProcessInfo.processInfo.systemUptime - start) * 1_000)
        if elapsed >= 1_000 || source == "rebuild" {
            ActivityLog.record("database.usage_report", result: "success", reason: source, durationMS: elapsed)
        }
        return report
    }

    static func readUsageReport(_ query: UsageQuery, timezone: TimeZone, db: Database, dateExpression: String? = nil) throws -> UsageReport {
        try Task.checkCancellation()
        // Another process may write after rebuilding; fall back to fact aggregation within the same read snapshot.
        let current = try dateExpression == nil && query.filters.isEmpty && Self.statisticsAreCurrent(db, timezone: timezone.identifier)
        StatisticsSQL.prepare(db, timezone: timezone)
        let factFilters = UsageFiltersSQL(query.filters)
        let codex = current ? "SELECT \(StatisticsSQL.columns) FROM statistics"
            : StatisticsSQL.aggregate(predicate: factFilters.predicate, dateExpression: dateExpression, query: query)
        // Keep the token cache independent of hourly updates. Merge time charges before grouping
        // and pagination so both cost views include them without inventing token components.
        let source = """
            WITH codex(\(StatisticsSQL.columns)) AS (\(codex)),
            combined(\(StatisticsSQL.columns),skydive_seconds,skydive_estimated_seconds) AS (
                SELECT *,NULL,NULL FROM codex
                UNION ALL
                SELECT u.device,:account,\(dateExpression ?? StatisticsSQL.dayExpression),:timezone,:dimension,
                    CASE :dimension WHEN 'all' THEN 'all' WHEN 'model' THEN 'value:Skydive'
                        WHEN 'thread' THEN 'value:' || u.thread_id ELSE 'unknown' END,
                    0,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,u.amount,0,0,0,
                    u.amount,u.amount IS NULL,u.amount,u.amount IS NULL,u.seconds,
                    CASE WHEN u.estimated THEN u.seconds ELSE 0 END
                FROM (\(SkydiveSQL.usage)) u LEFT JOIN threads t ON t.thread_id=u.thread_id AND t.device=u.device
                WHERE (:account='all' OR COALESCE('value:' || u.account_id,'unknown')=:account)
                    AND (\(factFilters.predicate))
            )
            """
        let dimension = [.total, .day].contains(query.grouping) ? "all" : query.grouping.rawValue
        let group = switch query.grouping {
        case .total: "NULL"
        case .day: "CASE WHEN date = 'unknown' THEN NULL ELSE date END"
        default: "CASE WHEN dimension_value = 'unknown' THEN NULL ELSE substr(dimension_value, 7) END"
        }
        var arguments: StatementArguments = ["timezone": timezone.identifier, "account": query.account.key,
                                             "dimension": dimension, "limit": query.limit + 1, "offset": query.offset]
        arguments += factFilters.arguments
        var filters = "timezone = :timezone AND account_key = :account AND dimension = :dimension"
        if let from = query.fromDate {
            filters += " AND date != 'unknown' AND date >= :from"
            arguments += ["from": from]
        }
        if let through = query.throughDate {
            filters += " AND date != 'unknown' AND date <= :through"
            arguments += ["through": through]
        }
        let order: String
        switch query.sort {
        case .automatic: order = query.grouping == .day ? "group_value IS NULL, group_value DESC" : "total_tokens DESC, group_value ASC"
        case .tokens: order = "total_tokens DESC, group_value ASC"
        case .amount: order = "known_amount IS NULL, known_amount DESC, group_value ASC"
        case .name:
            order = query.grouping == .thread
                ? """
                    COALESCE((SELECT COALESCE(parent.title, nt.parent_thread_id, nt.title) FROM threads nt
                    LEFT JOIN threads parent ON parent.thread_id=nt.parent_thread_id AND parent.device=nt.device
                    LEFT JOIN usage nu ON nu.thread_id=nt.thread_id AND nu.device=nt.device
                    WHERE nt.thread_id=group_value AND (:title_device IS NULL OR nt.device=:title_device)
                    GROUP BY nt.device ORDER BY MAX(nu.occurred_at) DESC, nt.device != 'local', nt.device LIMIT 1),
                    group_value) COLLATE NOCASE ASC, group_value ASC
                    """
                : "group_value ASC"
        }
        if query.sort == .name, query.grouping == .thread {
            let device: String?
            if case .value(let value) = query.filters.device { device = value } else { device = nil }
            arguments += ["title_device": device]
        }
        let rows = try Row.fetchAll(db, sql: """
            \(source)SELECT \(group) AS group_value, COUNT(*) OVER() AS total_groups,
                MIN(MIN(NULLIF(date, 'unknown'))) OVER() AS data_from_date,
                MAX(MAX(NULLIF(date, 'unknown'))) OVER() AS data_through_date,
                \(StatisticsSQL.summarySums), SUM(skydive_seconds) AS skydive_seconds,
                SUM(skydive_estimated_seconds) AS skydive_estimated_seconds
            FROM combined WHERE \(filters) GROUP BY group_value
            ORDER BY \(order)
            LIMIT :limit OFFSET :offset
            """, arguments: arguments)
        try Task.checkCancellation()
        // Unknown-date reporting needs only token totals, not component repricing or aggregation of every date.
        let unknownSQL = current ? """
            SELECT SUM(total_tokens) FROM statistics
            WHERE timezone = :timezone AND account_key = :account AND dimension = 'all' AND date = 'unknown'
            """ : """
            SELECT SUM(u.total_tokens) FROM usage u LEFT JOIN threads t ON t.thread_id = u.thread_id AND t.device = u.device
            WHERE (u.source = 'local' OR u.thread_id IS NOT NULL) AND (\(factFilters.predicate))
                AND (\(dateExpression ?? StatisticsSQL.dayExpression)) = 'unknown'
                AND (:account = 'all' OR CASE WHEN u.account_id IS NULL THEN 'unknown'
                     ELSE 'value:' || u.account_id END = :account)
            """
        let unknown = try Int64.fetchOne(db, sql: unknownSQL,
            arguments: ["timezone": timezone.identifier, "account": query.account.key] + factFilters.arguments) ?? 0
        var totalGroups: Int = rows.first?["total_groups"] ?? 0
        if rows.isEmpty && query.offset > 0 {
            var countArguments: StatementArguments = ["timezone": timezone.identifier, "account": query.account.key, "dimension": dimension]
            countArguments += factFilters.arguments
            if let from = query.fromDate { countArguments += ["from": from] }
            if let through = query.throughDate { countArguments += ["through": through] }
            totalGroups = try Int.fetchOne(db, sql: "\(source)SELECT COUNT(*) FROM (SELECT \(group) AS group_value FROM combined WHERE \(filters) GROUP BY group_value)", arguments: countArguments) ?? 0
        }
        let summaries = rows.prefix(query.limit).map(UsageSummary.init(row:))
        return UsageReport(timezone: timezone.identifier, grouping: query.grouping, fromDate: query.fromDate,
                           throughDate: query.throughDate, unknownDateTokens: unknown, rows: summaries, hasMore: rows.count > query.limit, totalGroups: totalGroups,
                           dataFromDate: rows.first?["data_from_date"], dataThroughDate: rows.first?["data_through_date"])
    }
}


public struct UsageFilterOptions: Sendable, Equatable {
    public let devices: [String]
    public let models: [String]
    public let projects: [String]
    public let accounts: [String]
}

extension UsageStore {
    public func usageAccountIDs(includeCloud: Bool) throws -> [String] {
        try pool.read { try Self.readUsageAccountIDs($0, includeCloud: includeCloud) }
    }

    private static func readUsageAccountIDs(_ db: Database, includeCloud: Bool) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT account_id FROM usage WHERE account_id IS NOT NULL
            UNION SELECT account_id FROM skydive_activity WHERE account_id IS NOT NULL
            UNION SELECT account_id FROM weekly_limit_cycles WHERE account_id IS NOT NULL
            \(includeCloud ? "UNION SELECT account_id FROM cloud_usage" : "")
            ORDER BY account_id
            """)
    }

    /// Load options independently of selected values so a filter cannot hide alternative choices.
    public func usageFilterOptions(_ query: UsageQuery = UsageQuery()) throws -> UsageFilterOptions {
        try query.validate()
        let identifier = try query.timezone ?? statisticsTimezone()
        guard let timezone = TimeZone(identifier: identifier) else { throw UsageQueryError.invalidTimezone }
        return try pool.read { db in
            StatisticsSQL.prepare(db, timezone: timezone)
            var filters = UsageFilters()
            filters.occurredFrom = query.filters.occurredFrom
            filters.occurredBefore = query.filters.occurredBefore
            filters.usesCycleTurnDates = query.filters.usesCycleTurnDates
            let scope = UsageFiltersSQL(filters)
            var predicate = "(u.source = 'local' OR u.thread_id IS NOT NULL) AND (\(scope.predicate))"
            var arguments = scope.arguments
            if query.fromDate != nil || query.throughDate != nil { arguments += ["timezone": identifier] }
            if let from = query.fromDate {
                predicate += " AND (\(StatisticsSQL.dayExpression)) >= :from AND (\(StatisticsSQL.dayExpression)) != 'unknown'"
                arguments += ["from": from]
            }
            if let through = query.throughDate {
                predicate += " AND (\(StatisticsSQL.dayExpression)) <= :through AND (\(StatisticsSQL.dayExpression)) != 'unknown'"
                arguments += ["through": through]
            }
            switch query.account {
            case .all: break
            case .unknown: predicate += " AND u.account_id IS NULL"
            case .account(let id): predicate += " AND u.account_id = :account"; arguments += ["account": id]
            }
            // Retained devices remain selectable even outside the current date or account scope.
            let devices = try String.fetchAll(db, sql: "SELECT device FROM usage UNION SELECT device FROM skydive_activity ORDER BY device")
            let models = try String.fetchAll(db, sql: """
                SELECT u.model FROM usage u WHERE \(predicate) AND u.model IS NOT NULL
                UNION SELECT u.model FROM (\(SkydiveSQL.usage)) u WHERE \(predicate) ORDER BY model
                """, arguments: arguments)
            let projects = try String.fetchAll(db, sql: "SELECT DISTINCT t.project_name FROM usage u JOIN threads t ON t.thread_id = u.thread_id AND t.device = u.device WHERE \(predicate) AND t.project_name IS NOT NULL ORDER BY t.project_name", arguments: arguments)
            let accounts = try Self.readUsageAccountIDs(db, includeCloud: false)
            return UsageFilterOptions(devices: devices, models: models, projects: projects, accounts: accounts)
        }
    }
}
