import Foundation
import GRDB

extension UsageStore {
    static func prepareAPIObservation(limits: CodexRateLimits, observedAt: Date,
                                      limitsSourceJSON: String? = nil, accountEmail: String? = nil) throws -> APISyncReport {
        guard observedAt.timeIntervalSince1970.isFinite else { throw CodexAPIError.invalidStatistics }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let limitsJSON = try limitsSourceJSON ?? String(decoding: encoder.encode(limits), as: UTF8.self)
        let account = limits.accountID
        let buckets = limits.rateLimitsByLimitId ?? limits.rateLimits.limitId.map { [$0: limits.rateLimits] } ?? [:]
        for (key, snapshot) in buckets {
            guard !key.isEmpty, snapshot.limitId == nil || snapshot.limitId == key else { throw CodexAPIError.invalidStatistics }
            for window in [snapshot.primary, snapshot.secondary].compactMap({ $0 }) {
                guard window.usedPercent.isFinite, window.usedPercent >= 0 else { throw CodexAPIError.invalidStatistics }
            }
        }
        let snapshot = try CurrentLimitSnapshot.parse(Data(limitsJSON.utf8), accountID: account,
            observedAt: observedAt.timeIntervalSince1970, source: "api", scopeKey: account.map { "account:" + $0 } ?? "api:unknown")
        let saved = 0
        let skipped = snapshot.windows.filter { $0.limitID == "codex" && $0.durationMinutes == 10_080 && $0.resetsAt == nil }.count
        var report = APISyncReport(accountID: account, observedAt: observedAt.timeIntervalSince1970,
                                   accountAvailable: account != nil,
                                   savedWindows: saved, skippedWindows: skipped,
                                   issue: nil)
        report.accountEmail = accountEmail
        report.currentLimits = snapshot
        return report
    }

    func saveAPIObservation(limits: CodexRateLimits, observedAt: Date,
                            limitsSourceJSON: String? = nil, accountEmail: String? = nil) throws -> APISyncReport {
        let report = try Self.prepareAPIObservation(limits: limits, observedAt: observedAt,
            limitsSourceJSON: limitsSourceJSON, accountEmail: accountEmail)
        try saveAPIObservation(report, observedAt: observedAt)
        return report
    }

    func saveAPIObservation(_ report: APISyncReport, observedAt: Date, validateLogin: () throws -> Void = {}) throws {
        try FileWriteLock(url: databaseURL.appendingPathExtension("write.lock")).withLock {
            try validateLogin()
            let isLatest = try pool.write { db in try Self.saveAPIReport(report, db: db) }
            if isLatest, let snapshot = report.currentLimits {
                try observeWeeklyLimits([snapshot])
                _ = try saveCompletedWeeklyCycles(now: observedAt)
            }
        }
    }

    func saveAPIFailure(_ issue: String, observedAt: Date = Date(), validateLogin: () throws -> Void = {}) throws {
        guard observedAt.timeIntervalSince1970.isFinite else { throw CodexAPIError.invalidStatistics }
        let report = APISyncReport(accountID: nil, observedAt: observedAt.timeIntervalSince1970,
            accountAvailable: false, savedWindows: 0, skippedWindows: 0, issue: issue)
        try FileWriteLock(url: databaseURL.appendingPathExtension("write.lock")).withLock {
            try validateLogin()
            _ = try pool.write { db in try Self.saveAPIReport(report, db: db) }
        }
    }

    private static func saveAPIReport(_ report: APISyncReport, db: Database) throws -> Bool {
        let previous = try String.fetchOne(db, sql: "SELECT value FROM app_metadata WHERE key = 'api_last_report'")
            .map { try JSONDecoder().decode(APISyncReport.self, from: Data($0.utf8)) }
        // Keep source status across local syncs; older observations must not overwrite newer failures or accounts.
        if let previousDate = previous?.observedAt, let date = report.observedAt, previousDate > date { return false }
        let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        try db.execute(sql: "INSERT INTO app_metadata(key, value) VALUES ('api_last_report', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                       arguments: [json])
        return true
    }
}
