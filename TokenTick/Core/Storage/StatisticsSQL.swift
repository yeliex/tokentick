import Foundation
import GRDB

enum StatisticsSQL {
    // Use the same date semantics for summaries and records; do not infer local dates from UTC date-only facts.
    static let dayExpression = """
        CASE WHEN u.occurred_at IS NOT NULL THEN COALESCE(tokentick_day(u.occurred_at), 'unknown')
             WHEN :timezone IN ('UTC', 'GMT') THEN COALESCE(u.usage_date, 'unknown')
             ELSE 'unknown' END
        """

    static func prepare(_ db: Database, timezone: TimeZone) {
        db.add(function: DatabaseFunction("tokentick_contains", argumentCount: 2, pure: true) { values in
            guard let text = String.fromDatabaseValue(values[0]), let term = String.fromDatabaseValue(values[1]) else { return false }
            return text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX")) != nil
        })
        let style = Date.ISO8601FormatStyle(timeZone: timezone).year().month().day().dateSeparator(.dash)
        db.add(function: DatabaseFunction("tokentick_day", argumentCount: 1, pure: true) { values in
            guard let timestamp = Double.fromDatabaseValue(values[0]), timestamp.isFinite else { return nil }
            return autoreleasepool { Date(timeIntervalSince1970: timestamp).formatted(style) }
        })
        db.add(function: DatabaseFunction("tokentick_known_amount", argumentCount: 5, pure: true) { values in
            var amount: Int64 = 0
            for value in values.prefix(4) {
                guard let component = Int64.fromDatabaseValue(value) else { continue }
                let sum = amount.addingReportingOverflow(component)
                guard !sum.overflow else { throw PriceError.amountOverflow }
                amount = sum.partialValue
            }
            return amount == 0 && values[4].isNull ? nil : amount
        })
    }

    static let groupColumns = "device, account_key, date, timezone, dimension, dimension_value"

    private static let metricColumns = """
        total_tokens, input_tokens,
        output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens, input_amount,
        output_amount, cache_read_amount, cache_write_amount, complete_amount, unpriced_tokens,
        unattributed_tokens, record_count, known_amount, unpriced_records, api_known_amount, api_unpriced_records
        """

    static var columns: String { "\(groupColumns), \(metricColumns)" }

    static let factAmounts = """
        tokentick_known_amount(u.input_amount, u.output_amount, u.cache_read_amount, u.cache_write_amount, u.amount) AS known_amount,
        tokentick_known_amount(u.api_input_amount,u.api_output_amount,u.api_cache_read_amount,u.api_cache_write_amount,u.api_amount) AS api_known_amount
        """

    static let factSums = """
        SUM(total_tokens) AS total_tokens, SUM(input_tokens) AS input_tokens, SUM(output_tokens) AS output_tokens,
        SUM(cache_read_tokens) AS cache_read_tokens, SUM(cache_write_tokens) AS cache_write_tokens,
        SUM(reasoning_tokens) AS reasoning_tokens, SUM(input_amount) AS input_amount,
        SUM(output_amount) AS output_amount, SUM(cache_read_amount) AS cache_read_amount,
        SUM(cache_write_amount) AS cache_write_amount, SUM(amount) AS complete_amount,
        SUM(CASE WHEN amount IS NULL THEN total_tokens ELSE 0 END) AS unpriced_tokens,
        SUM(CASE WHEN thread_id IS NULL THEN total_tokens ELSE 0 END) AS unattributed_tokens,
        COUNT(*) AS record_count, SUM(known_amount) AS known_amount,
        SUM(CASE WHEN amount IS NULL THEN 1 ELSE 0 END) AS unpriced_records,
        SUM(api_known_amount) AS api_known_amount, SUM(api_amount IS NULL) AS api_unpriced_records
        """

    static let summarySums = """
        SUM(record_count) AS records, SUM(total_tokens) AS total_tokens, SUM(input_tokens) AS input_tokens,
        SUM(output_tokens) AS output_tokens, SUM(cache_read_tokens) AS cache_read_tokens,
        SUM(cache_write_tokens) AS cache_write_tokens, SUM(reasoning_tokens) AS reasoning_tokens,
        SUM(known_amount) AS known_amount, SUM(api_known_amount) AS api_known_amount,
        SUM(api_unpriced_records) AS api_unpriced_records, SUM(input_amount) AS input_amount,
        SUM(output_amount) AS output_amount, SUM(cache_read_amount) AS cache_read_amount,
        SUM(cache_write_amount) AS cache_write_amount, SUM(complete_amount) AS complete_amount,
        SUM(unpriced_tokens) AS unpriced_tokens, SUM(unpriced_records) AS unpriced_records,
        SUM(unattributed_tokens) AS unattributed_tokens
        """

    /// Aggregate by day, task, and model in SQLite before expanding dimensions to avoid multiplying every record.
    static var aggregate: String { aggregate(predicate: "1") }

    static func aggregate(predicate: String, dateExpression: String? = nil, query: UsageQuery? = nil) -> String {
        // Cache rebuilds need every dimension; direct queries expand only the requested dimension and account scope.
        let dimensions = query == nil
            ? "SELECT 'all' AS dimension UNION ALL SELECT 'thread' UNION ALL SELECT 'project' UNION ALL SELECT 'model'"
            : "SELECT :dimension AS dimension"
        let scopes = query.map { $0.account == .all ? "SELECT 0 AS scope" : "SELECT 1 AS scope" }
            ?? "SELECT 0 AS scope UNION ALL SELECT 1"
        return """
        WITH facts AS (
            SELECT \(dateExpression ?? dayExpression) AS day,
                u.device, u.account_id, u.thread_id, t.project_name, u.model, u.total_tokens,
                u.input_tokens, u.output_tokens, u.cache_read_tokens, u.cache_write_tokens, u.reasoning_tokens,
                u.input_amount, u.output_amount, u.cache_read_amount, u.cache_write_amount, u.amount,
                u.api_amount, \(factAmounts)
            FROM usage u LEFT JOIN threads t ON t.thread_id = u.thread_id AND t.device = u.device
            WHERE (u.source = 'local' OR u.thread_id IS NOT NULL) AND (\(predicate))
        ), compact AS MATERIALIZED (
            SELECT device, day, account_id, thread_id, project_name, model, \(factSums)
            FROM facts GROUP BY device, day, account_id, thread_id, project_name, model
        )
        SELECT device, CASE WHEN scope = 0 THEN 'all' WHEN account_id IS NULL THEN 'unknown' ELSE 'value:' || account_id END AS account_key,
            day AS date, :timezone AS timezone, dimension,
            CASE dimension WHEN 'all' THEN 'all'
                WHEN 'thread' THEN COALESCE('value:' || thread_id, 'unknown')
                WHEN 'project' THEN COALESCE('value:' || project_name, 'unknown')
                WHEN 'model' THEN COALESCE('value:' || model, 'unknown') END AS dimension_value,
            SUM(total_tokens), SUM(input_tokens), SUM(output_tokens), SUM(cache_read_tokens), SUM(cache_write_tokens),
            SUM(reasoning_tokens), SUM(input_amount), SUM(output_amount), SUM(cache_read_amount), SUM(cache_write_amount),
            SUM(complete_amount), SUM(unpriced_tokens), SUM(unattributed_tokens), SUM(record_count), SUM(known_amount), SUM(unpriced_records),
            SUM(api_known_amount), SUM(api_unpriced_records)
        FROM compact
        CROSS JOIN (\(scopes))
        CROSS JOIN (\(dimensions))
        GROUP BY device, account_key, day, dimension, dimension_value
        """
    }
}
