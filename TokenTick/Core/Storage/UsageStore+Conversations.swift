import Foundation
import GRDB

public struct ConversationPage: Sendable {
    public let rows: [UsageConversation]
    public let totalGroups: Int
    public let hasMore: Bool
    public let totals: UsageReport
}

public struct UsageConversation: Sendable, Equatable, Identifiable {
    public var id: String? { summary.group }
    public let thread: ThreadInfo?
    public let ownThread: ThreadInfo?
    public let summary: UsageSummary
    public let own: UsageSummary?
    public let children: [Self]
    public let agentCount: Int
    public let totalAgentCount: Int
    public let skydiveDay: String?
    public let autoExpand: Bool
    private let devices: [String]
    private let throughRecordID: Int64

    /// Keep the displayed membership and the original filters, including exact rolling bounds.
    public func focusedQuery(_ query: UsageQuery, ownOnly: Bool = false) -> UsageQuery {
        var result = query
        result.offset = 0
        // Newer inserts must not shift OFFSET while the user pages through an open sheet.
        result.filters.throughRecordID = throughRecordID
        guard id != nil else { return result.focused(on: .thread, value: nil) }
        var members: [String: [String]] = [:]
        func include(_ node: Self) {
            guard let id = node.id else { return }
            for device in node.devices { members[device, default: []].append(id) }
            if !ownOnly { node.children.forEach(include) }
        }
        include(self)
        result.filters.conversationMembers = members
        return result
    }

    fileprivate struct Source {
        struct Node: Decodable {
            let id: String?
            let title: String?
            let project: String?
            let nickname: String?
        }
        let device: String
        let path: [Node]
        let lastActive: Double?
        let lastID: Int64
        let skydiveDay: String?
        let usage: UsageSummary?

        func thread(at depth: Int) -> ThreadInfo? {
            let node = path[depth]
            let parent = depth > 0 ? path[depth - 1] : nil
            return node.id.map { ThreadInfo(id: $0, device: device, title: node.title, projectName: node.project,
                lastActiveAt: lastActive, parentThreadID: parent?.id, parentTitle: parent?.title, agentNickname: node.nickname) }
        }
    }

    // The first matching source is the most recently active one. Group only siblings
    // with the same ID, so conflicting device mappings cannot move a task to another root.
    fileprivate init?(sources: [Source], depth: Int, recent: Bool, query: UsageQuery) {
        guard let latest = sources.first(where: { $0.usage != nil }) else { return nil }
        let node = latest.path[depth]
        skydiveDay = latest.skydiveDay
        thread = latest.thread(at: depth)
        throughRecordID = sources.map(\.lastID).max() ?? latest.lastID
        let direct = sources.filter { $0.path.count == depth + 1 && $0.usage != nil }
        ownThread = direct.first?.thread(at: depth)
        devices = direct.map(\.device)
        own = direct.isEmpty ? nil : .combining(direct.compactMap(\.usage), group: node.id)
        let descendants = sources.filter { $0.path.count > depth + 1 }
        let branches = Dictionary(grouping: descendants) { $0.path[depth + 1].id }
        children = branches.values.compactMap {
            Self(sources: $0, depth: depth + 1, recent: recent, query: query)
        }.sorted { a, b in
            if recent {
                let lhs = a.thread?.lastActiveAt ?? -.infinity, rhs = b.thread?.lastActiveAt ?? -.infinity
                if lhs != rhs { return lhs > rhs }
            } else {
                switch query.sort {
                case .automatic, .tokens:
                    if a.summary.totalTokens != b.summary.totalTokens { return a.summary.totalTokens > b.summary.totalTokens }
                case .amount:
                    let lhs = a.summary.knownAmountNanoUSD ?? -1, rhs = b.summary.knownAmountNanoUSD ?? -1
                    if lhs != rhs { return lhs > rhs }
                case .name:
                    let lhs = a.thread?.agentNickname ?? a.id ?? "", rhs = b.thread?.agentNickname ?? b.id ?? ""
                    if lhs != rhs { return lhs.localizedStandardCompare(rhs) == .orderedAscending }
                }
            }
            return (a.id ?? "") < (b.id ?? "")
        }
        summary = .combining(sources.compactMap(\.usage), group: node.id)
        totalAgentCount = Set(descendants.compactMap { $0.path.last?.id }).count
        agentCount = Set(descendants.compactMap { $0.usage?.group }).count
        autoExpand = !children.isEmpty && (!query.filters.search.isEmpty || (own == nil && query.filters.model != .all))
    }
}

extension UsageStore {
    public func conversationPage(_ query: UsageQuery) throws -> ConversationPage {
        try query.validate()
        let identifier = try query.timezone ?? statisticsTimezone()
        guard let timezone = TimeZone(identifier: identifier) else { throw UsageQueryError.invalidTimezone }
        return try pool.read { db in
            var total = query
            total.grouping = .total
            total.offset = 0
            let totals = try Self.readUsageReport(total, timezone: timezone, db: db)
            let page = try Self.readConversations(query, recent: false, timezone: timezone, db: db)
            return ConversationPage(rows: page.rows, totalGroups: page.count, hasMore: query.offset + page.rows.count < page.count,
                                    totals: totals)
        }
    }

    static func readConversations(_ query: UsageQuery, recent: Bool, timezone: TimeZone, db: Database) throws
        -> (rows: [UsageConversation], count: Int) {
        try Task.checkCancellation()
        let cached = try !recent && query.filters.isEmpty && statisticsAreCurrent(db, timezone: timezone.identifier)
        var arguments: StatementArguments = ["limit": query.limit, "offset": query.offset, "timezone": timezone.identifier,
                                             "account": query.account.key]
        StatisticsSQL.prepare(db, timezone: timezone)
        if let from = query.fromDate { arguments += ["from": from] }
        if let through = query.throughDate { arguments += ["through": through] }
        func dates(_ column: String) -> String {
            var sql = ""
            if query.fromDate != nil { sql += " AND \(column) >= :from" }
            if query.throughDate != nil { sql += " AND \(column) <= :through" }
            return sql
        }
        let account = "(:account='all' OR COALESCE('value:' || u.account_id,'unknown')=:account)"
        let factDates = dates("NULLIF((\(StatisticsSQL.dayExpression)),'unknown')")
        let filters = UsageFiltersSQL(query.filters)
        arguments += filters.arguments
        let usage: String
        if cached {
            usage = """
                SELECT device, CASE WHEN dimension_value != 'unknown' THEN substr(dimension_value, 7) END AS group_value,
                    (SELECT MAX(u.occurred_at) FROM usage u WHERE u.device=s.device AND \(account)
                        AND u.thread_id=substr(s.dimension_value, 7) \(factDates)) AS last_active,
                    (SELECT MAX(id) FROM usage) AS last_id, \(StatisticsSQL.summarySums)
                FROM statistics s WHERE dimension='thread' AND timezone=:timezone AND account_key=:account \(dates("NULLIF(date,'unknown')"))
                GROUP BY device, dimension_value
                """
        } else {
            usage = """
                WITH facts AS (
                    SELECT u.*, \(StatisticsSQL.factAmounts)
                    FROM usage u LEFT JOIN threads t ON t.device=u.device AND t.thread_id=u.thread_id
                    WHERE (u.source='local' OR u.thread_id IS NOT NULL) AND (\(filters.predicate)) AND \(account) \(factDates)
                )
                SELECT device, thread_id AS group_value, MAX(occurred_at) AS last_active, MAX(id) AS last_id,
                    COUNT(*) AS records, \(StatisticsSQL.factSums)
                FROM facts GROUP BY device, thread_id
                """
        }
        // Count the other active agents only for selected roots. Keep model and search
        // predicates on the fact query so unrelated requests never enter the sums.
        var others = ""
        if query.filters.model != .all || !query.filters.search.isEmpty {
            var scope = query.filters
            scope.model = .all; scope.search = ""
            others = """
                UNION
                SELECT p.position,x.device,x.id,x.path FROM page p JOIN tree x ON x.root=p.root
                WHERE EXISTS (SELECT 1 FROM usage u JOIN threads t ON t.device=u.device AND t.thread_id=u.thread_id
                    WHERE u.device=x.device AND u.thread_id=x.id AND (\(UsageFiltersSQL(scope).predicate)) AND \(account) \(factDates))
                """
        }
        let order: String = switch query.sort {
        case _ where recent: "last_active DESC"
        case .automatic, .tokens: "tokens DESC"
        case .amount: "cost DESC"
        case .name: "title COLLATE NOCASE"
        }
        // Resolve explicit spawn paths before LIMIT. Missing metadata or unreachable cycles
        // fall back to a standalone task. The path retains ancestors without matching usage.
        let node = "json_object('id',t.thread_id,'title',t.title,'project',t.project_name,'nickname',t.agent_nickname)"
        // Overview counts main threads with their own usage, even when activity has no timestamp.
        let count = recent ? """
            SELECT COUNT(DISTINCT c.group_value) AS total FROM contributions c
            LEFT JOIN threads t ON t.device=c.device AND t.thread_id=c.group_value
            WHERE t.parent_thread_id IS NULL AND c.skydive_day IS NULL
            """ : "SELECT COUNT(*) AS total FROM roots"
        let rows = try Row.fetchAll(db, sql: """
            WITH RECURSIVE tree(device,id,root,path) AS (
                SELECT t.device,t.thread_id,t.thread_id,json_array(\(node)) FROM threads t
                WHERE t.parent_thread_id IS NULL OR NOT EXISTS (
                    SELECT 1 FROM threads p WHERE p.device=t.device AND p.thread_id=t.parent_thread_id)
                UNION ALL
                SELECT t.device,t.thread_id,p.root,json_insert(p.path,'$[#]',\(node))
                FROM tree p JOIN threads t ON t.device=p.device AND t.parent_thread_id=p.id
            ), contributions AS (
                SELECT device, group_value, last_active, last_id, records, total_tokens,
                    input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, reasoning_tokens,
                    input_amount, output_amount, cache_read_amount, cache_write_amount,
                    known_amount, complete_amount, unpriced_tokens, unpriced_records, unattributed_tokens,
                    api_known_amount, api_unpriced_records,
                    NULL AS skydive_day, NULL AS skydive_seconds, NULL AS skydive_estimated_seconds
                FROM (\(usage))
                UNION ALL
                SELECT u.device, u.thread_id, MAX(u.last_active), MIN(u.id), 0, 0,
                    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
                    SUM(u.amount), SUM(u.amount), 0, SUM(u.amount IS NULL), 0,
                    SUM(u.amount), SUM(u.amount IS NULL),
                    tokentick_day(u.occurred_at), SUM(u.seconds), SUM(CASE WHEN u.estimated THEN u.seconds ELSE 0 END)
                FROM (\(SkydiveSQL.usage)) u LEFT JOIN threads t ON t.device=u.device AND t.thread_id=u.thread_id
                WHERE (\(filters.predicate)) AND \(account) \(factDates)
                GROUP BY u.device, u.thread_id
            ), members AS MATERIALIZED (
                SELECT c.*, COALESCE(t.root,c.group_value) AS root,
                    COALESCE(t.path,json_array(json_object('id',c.group_value,
                        'title',CASE WHEN c.skydive_day IS NOT NULL THEN 'Skydive' END))) AS path
                FROM contributions c LEFT JOIN tree t ON t.device=c.device AND t.id=c.group_value
            ), roots AS (
                SELECT root,MAX(last_active) AS last_active,SUM(total_tokens) AS tokens,SUM(known_amount) AS cost,
                    COALESCE(json_extract(path,'$[0].title'),root) AS title
                FROM members \(recent ? "WHERE root IS NOT NULL" : "")
                GROUP BY root \(recent ? "HAVING MAX(last_active) IS NOT NULL" : "")
            ), page AS (
                SELECT root,ROW_NUMBER() OVER (ORDER BY \(order),root) AS position FROM roots
                ORDER BY position LIMIT :limit OFFSET :offset
            ), paths AS (
                SELECT p.position,m.device,m.group_value,m.path FROM page p JOIN members m ON m.root IS p.root
                \(others)
            )
            SELECT counts.total,p.position,p.device,p.path,c.* FROM (\(count)) counts
            LEFT JOIN paths p ON 1 LEFT JOIN contributions c ON c.device=p.device AND c.group_value IS p.group_value
            ORDER BY p.position,c.last_active DESC,p.device!='local',p.device,p.group_value
            """, arguments: arguments)
        try Task.checkCancellation()
        let decoder = JSONDecoder()
        var grouped: [Int: [UsageConversation.Source]] = [:]
        for row in rows {
            guard let position: Int = row["position"] else { continue }
            let path: String = row["path"]
            let lastID: Int64? = row["last_id"]
            grouped[position, default: []].append(UsageConversation.Source(device: row["device"],
                path: try decoder.decode([UsageConversation.Source.Node].self, from: Data(path.utf8)),
                lastActive: row["last_active"], lastID: lastID ?? 0, skydiveDay: row["skydive_day"],
                usage: lastID == nil ? nil : UsageSummary(row: row)))
        }
        return (grouped.sorted { $0.key < $1.key }.compactMap {
            UsageConversation(sources: $0.value, depth: 0, recent: recent, query: query)
        }, rows.first?["total"] ?? 0)
    }
}
