import Foundation
import GRDB

public struct CloudUsageSyncPosition: Codable, Sendable, Equatable {
    public let fetchedAt: Date
    public let through: String

    public init(fetchedAt: Date, through: String) {
        self.fetchedAt = fetchedAt
        self.through = through
    }
}

extension UsageStore {
    public func cloudUsageSyncPosition(accountID: String) throws -> CloudUsageSyncPosition? {
        try pool.read { try Self.readCloudUsageSyncPosition(accountID: accountID, db: $0) }
    }

    @discardableResult
    public func saveCloudUsage(accountID: String, days: [CloudUsageDay], fetchedAt: Date, through: String? = nil) throws -> Bool {
        try Task.checkCancellation()
        return try FileWriteLock(url: databaseURL.appendingPathExtension("write.lock")).withLock {
            try pool.write { db in
                try Task.checkCancellation()
                let previousPosition = try Self.readCloudUsageSyncPosition(accountID: accountID, db: db)
                if through != nil, let previousPosition, previousPosition.fetchedAt > fetchedAt { return false }
                let decoder = JSONDecoder(), encoder = JSONEncoder()
                var changed = false
                for day in days where day.accountID == accountID {
                    try Task.checkCancellation()
                    let previous = try String.fetchOne(db, sql: """
                        SELECT models_json FROM cloud_usage WHERE account_id = ? AND utc_date = ?
                        """, arguments: [accountID, day.date]).map {
                            try CloudUsageDay(accountID: accountID, date: day.date,
                                models: decoder.decode([CloudModelUsage].self, from: Data($0.utf8)))
                        }
                    let merged = previous.map { day.retainingKnownAmounts(from: $0) } ?? day
                    if merged.models.isEmpty {
                        guard previous != nil else { continue }
                        try db.execute(sql: "DELETE FROM cloud_usage WHERE account_id = ? AND utc_date = ?",
                                       arguments: [accountID, day.date])
                    } else {
                        guard merged.models != previous?.models else { continue }
                        let json = try String(decoding: encoder.encode(merged.models), as: UTF8.self)
                        try db.execute(sql: """
                            INSERT INTO cloud_usage (account_id, utc_date, models_json) VALUES (?, ?, ?)
                            ON CONFLICT(account_id, utc_date) DO UPDATE SET models_json = excluded.models_json
                            """, arguments: [accountID, merged.date, json])
                    }
                    changed = true
                }
                if let through {
                    let position = CloudUsageSyncPosition(fetchedAt: fetchedAt, through: through)
                    let json = try String(decoding: encoder.encode(position), as: UTF8.self)
                    try db.execute(sql: """
                        INSERT INTO app_metadata (key, value) VALUES (?, ?)
                        ON CONFLICT(key) DO UPDATE SET value = excluded.value
                        """, arguments: ["cloud_usage_sync:" + accountID, json])
                }
                try Task.checkCancellation()
                return changed
            }
        }
    }

    private static func readCloudUsageSyncPosition(accountID: String, db: Database) throws -> CloudUsageSyncPosition? {
        try String.fetchOne(db, sql: "SELECT value FROM app_metadata WHERE key = ?",
                            arguments: ["cloud_usage_sync:" + accountID]).map {
            try JSONDecoder().decode(CloudUsageSyncPosition.self, from: Data($0.utf8))
        }
    }

    public func cloudUsageDays(accountID: String?, limit: Int = Int.max) throws -> [CloudUsageDay] {
        try pool.read { try Self.readCloudUsageDays(accountID: accountID, limit: limit, db: $0) }
    }

    static func readCloudCycleUsage(accountID: String, from: Double, before: Double, db: Database) throws -> UsageSummary? {
        guard from < before else { return nil }
        var query = UsageQuery(account: .account(accountID))
        query.filters.occurredFrom = from
        query.filters.occurredBefore = before
        query.filters.usesCycleTurnDates = true
        return try readCloudUsage(query: query, allowOverlap: false, db: db).reduce(nil) { summary, row in
            UsageSummary.addingCloud(row.1, to: summary, group: nil)
        }
    }

    private static func readCloudUsageDays(accountID: String?, from: String? = nil, through: String? = nil,
                                           limit: Int = Int.max, db: Database) throws -> [CloudUsageDay] {
        try Task.checkCancellation()
        var predicate = "1"
        var arguments: StatementArguments = ["limit": max(0, limit)]
        if let accountID { predicate += " AND account_id = :account"; arguments += ["account": accountID] }
        if let from { predicate += " AND utc_date >= :from"; arguments += ["from": from] }
        if let through { predicate += " AND utc_date <= :through"; arguments += ["through": through] }
        let decoder = JSONDecoder()
        return try Row.fetchAll(db, sql: """
            SELECT account_id, utc_date, models_json FROM cloud_usage
            WHERE \(predicate) ORDER BY utc_date DESC, account_id LIMIT :limit
            """, arguments: arguments).map { row in
                let json: String = row["models_json"]
                return try CloudUsageDay(accountID: row["account_id"], date: row["utc_date"],
                    models: decoder.decode([CloudModelUsage].self, from: Data(json.utf8)))
            }
    }

    static func readCloudUsage(query: UsageQuery, allowOverlap: Bool, db: Database) throws -> [(Date, CloudModelUsage)] {
        guard query.filters.device == .all else { return [] }
        let accountID: String?
        switch query.account {
        case .all: accountID = nil
        case .account(let id): accountID = id
        case .unknown: return []
        }
        let timezone = TimeZone(identifier: query.timezone ?? "") ?? .gmt
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timezone
        let localDay = Date.ISO8601FormatStyle(timeZone: timezone).year().month().day().dateSeparator(.dash)
        let utcDay = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day().dateSeparator(.dash)
        let lower = query.filters.occurredFrom.map(Date.init(timeIntervalSince1970:))
        let upper = query.filters.occurredBefore.map(Date.init(timeIntervalSince1970:))
        // Convert the query's time bounds to the labels anchored at noon in UTC+8 before selecting candidate rows.
        let cycle = query.filters.usesCycleTurnDates
        let firstDate = lower.map { cycle ? $0 : calendar.startOfDay(for: $0) }
        let lastDate = upper.flatMap { cycle ? $0 : calendar.dateInterval(of: .day, for: $0)?.end }
        let days = try readCloudUsageDays(accountID: accountID,
            from: firstDate?.addingTimeInterval(-4 * 3600).formatted(utcDay),
            through: lastDate?.addingTimeInterval(-4 * 3600).formatted(utcDay), db: db)
        return try days.flatMap { day -> [(Date, CloudModelUsage)] in
            try Task.checkCancellation()
            guard let time = day.accountingTime else { return [] }
            let label = time.formatted(localDay)
            if let from = query.fromDate, label < from { return [] }
            if let through = query.throughDate, label > through { return [] }
            if cycle {
                guard time >= (lower ?? .distantPast), time < (upper ?? .distantFuture) else { return [] }
            } else if let interval = calendar.dateInterval(of: .day, for: time) {
                guard interval.end > (lower ?? .distantPast), interval.start < (upper ?? .distantFuture) else { return [] }
            }
            let potentiallyOverlapping = !allowOverlap && day.models.contains(where: \.inferredFromLocalClient)
                ? try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM usage
                        WHERE source = 'local' AND usage_date = ? AND (account_id = ? OR account_id IS NULL))
                    """, arguments: [day.date, day.accountID]) ?? false
                : false
            // The desktop aggregate has no request IDs. With local coverage, include it only in the Cloud view.
            return day.models.compactMap { row in
                guard !row.inferredFromLocalClient || !potentiallyOverlapping else { return nil }
                guard row.tokens != nil || row.input != nil || row.cached != nil || row.output != nil
                    || row.amountNanoUSD != nil else { return nil }
                return (time, row)
            }
        }
    }
}
