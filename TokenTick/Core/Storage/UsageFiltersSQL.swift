import GRDB

/// Filter summaries and records in SQLite; never aggregate a limited result page as the full dataset.
struct UsageFiltersSQL {
    let predicate: String
    let arguments: StatementArguments

    init(_ filters: UsageFilters) {
        var parts: [String] = []
        var values = StatementArguments()
        for (key, column, filter) in [
            ("device", "u.device", filters.device), ("thread", "u.thread_id", filters.thread), ("project", "t.project_name", filters.project),
            ("model", "u.model", filters.model), ("day", "NULLIF(\(StatisticsSQL.dayExpression), 'unknown')", filters.day)
        ] {
            switch filter {
            case .all: break
            case .unknown: parts.append("\(column) IS NULL")
            case .value(let value):
                parts.append("\(column) = :filter_\(key)")
                values += StatementArguments(["filter_\(key)": value])
            }
        }
        if let through = filters.throughRecordID {
            // Hourly Skydive rows use negated IDs, so a newer hour has a smaller ID.
            parts.append(through < 0 ? "u.id BETWEEN :through_record AND -1" : "u.id BETWEEN 0 AND :through_record")
            values += ["through_record": through]
        }
        if let members = filters.conversationMembers {
            let devices = members.keys.sorted().enumerated().map { index, device in
                values += ["branch_device\(index)": device]
                let ids = members[device, default: []].enumerated().map { offset, id in
                    let key = "branch_\(index)_\(offset)"
                    values += [key: id]
                    return ":\(key)"
                }
                return "(u.device = :branch_device\(index) AND u.thread_id IN (\(ids.joined(separator: ","))))"
            }
            parts.append(devices.isEmpty ? "0" : "(\(devices.joined(separator: " OR ")))")
        }
        if !filters.search.isEmpty {
            parts.append("""
                CASE WHEN u.id<0 THEN tokentick_contains(u.model, :filter_search) OR EXISTS (
                    SELECT 1 FROM skydive_tasks s WHERE s.device=u.device AND s.account_id IS u.account_id
                        AND s.created>=u.occurred_at AND s.created<u.occurred_at+3600
                        AND tokentick_contains(s.task_id, :filter_search))
                ELSE tokentick_contains(u.thread_id, :filter_search)
                 OR tokentick_contains(t.agent_nickname, :filter_search)
                 OR (u.device, u.thread_id) IN (
                    WITH RECURSIVE matches(device,id) AS (
                        SELECT device,thread_id FROM threads WHERE tokentick_contains(title, :filter_search)
                        UNION
                        SELECT t.device,t.thread_id FROM threads t JOIN matches m ON t.device=m.device AND t.parent_thread_id=m.id
                    ) SELECT device,id FROM matches)
                END
                """)
            values += ["filter_search": filters.search]
        }
        // Cycle membership follows the first start of the turn, including later responses.
        let timestamp = filters.usesCycleTurnDates
            ? "COALESCE((SELECT MIN(v.turn_started_at) FROM usage v WHERE v.turn_key = u.turn_key), u.occurred_at)"
            : "u.occurred_at"
        if filters.usesCycleTurnDates { parts.append("u.source = 'local'") }
        if let from = filters.occurredFrom {
            parts.append("\(timestamp) >= :occurred_from")
            values += ["occurred_from": from]
        }
        if let before = filters.occurredBefore {
            parts.append("\(timestamp) < :occurred_before")
            values += ["occurred_before": before]
        }
        predicate = parts.isEmpty ? "1" : parts.joined(separator: " AND ")
        arguments = values
    }
}
