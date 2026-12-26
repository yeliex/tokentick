import Foundation
import GRDB

enum SkydiveSQL {
    // The negative row key and daily group key exist only in the combined query.
    // No Codex thread, turn or response identifier is assigned to activity.
    static let usage = """
        SELECT -a.id AS id, a.device, a.account_id, 'Skydive' AS model, 'local' AS source,
            'skydive:' || a.device || ':' || tokentick_day(a.occurred_at) AS thread_id,
            a.occurred_at, date(a.occurred_at,'unixepoch') AS usage_date, NULL AS turn_key,
            a.seconds, a.estimated, a.speed, a.amount,
            MAX(COALESCE((SELECT MAX(created)
                FROM skydive_tasks WHERE device=a.device AND account_id IS a.account_id
                AND created>=a.occurred_at AND created<a.occurred_at+3600), a.occurred_at),
                COALESCE((SELECT MAX(last_activity)
                FROM skydive_tasks WHERE device=a.device AND account_id IS a.account_id
                AND last_activity>=a.occurred_at AND last_activity<a.occurred_at+3600), a.occurred_at)) AS last_active
        FROM skydive_activity a
        """
}

extension UsageStore {
    func skydiveFingerprint(device: String, sourceRevision: Int) throws -> String? {
        try pool.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM app_metadata WHERE key=?",
                                arguments: ["skydive:\(device):\(sourceRevision)"])
        }
    }

    func hasNewSkydiveHours(_ snapshot: SkydiveSnapshot, device: String) throws -> Bool {
        try pool.read { db in
            let known = try Double.fetchSet(db, sql: "SELECT occurred_at FROM skydive_activity WHERE device=?", arguments: [device])
            return snapshot.hours.contains { !known.contains($0.start.timeIntervalSince1970) }
        }
    }

    /// Each source reports cumulative seconds. Replace an estimate with native evidence even
    /// when smaller, and keep the first attribution when the device signs into another account.
    @discardableResult
    func saveSkydive(_ snapshot: SkydiveSnapshot, device: String, accountID: String?, sourceRevision: Int = 0) throws -> Bool {
        try FileWriteLock(url: databaseURL.appendingPathExtension("write.lock")).withLock {
            try pool.write { db in
                var changed = false
                let existing = try db.makeStatement(sql: """
                    SELECT seconds,estimated,speed FROM skydive_activity WHERE device=? AND occurred_at=?
                    """)
                let save = try db.makeStatement(sql: """
                    INSERT INTO skydive_activity(device,account_id,occurred_at,seconds,estimated,speed,amount)
                    VALUES (?,NULLIF(?,''),?,?,?,?,?)
                    ON CONFLICT(device,occurred_at) DO UPDATE SET seconds=excluded.seconds, estimated=excluded.estimated,
                        speed=excluded.speed, amount=excluded.amount
                    """)
                for hour in snapshot.hours {
                    try Task.checkCancellation()
                    let timestamp = hour.start.timeIntervalSince1970
                    let prior = try Row.fetchOne(existing, arguments: [device, timestamp])
                    let speed: String? = prior?["speed"] ?? snapshot.speed
                    let seconds = hour.estimated ? max(hour.seconds, prior?["seconds"] ?? 0) : hour.seconds
                    if let prior {
                        let wasEstimate: Bool = prior["estimated"]
                        if hour.estimated && !wasEstimate { continue }
                        if hour.estimated == wasEstimate && seconds == prior["seconds"] && speed == prior["speed"] { continue }
                    }
                    let amount = try SkydivePricing.amount(seconds: seconds, speed: speed)
                    try save.execute(arguments: [device, accountID, timestamp, seconds, hour.estimated, speed, amount])
                    changed = true
                }
                let task = try db.makeStatement(sql: """
                    INSERT INTO skydive_tasks(device,task_id,account_id,created,last_activity)
                    SELECT device,?,account_id,?,? FROM skydive_activity
                    WHERE device=? AND occurred_at<=? AND occurred_at>?-3600
                    ON CONFLICT(device,task_id) DO UPDATE SET last_activity=excluded.last_activity
                    WHERE last_activity<excluded.last_activity
                    """)
                for entry in snapshot.tasks {
                    try Task.checkCancellation()
                    let created = entry.created.timeIntervalSince1970
                    try task.execute(arguments: [entry.id, created, entry.lastActivity.timeIntervalSince1970, device, created, created])
                    if db.changesCount > 0 { changed = true }
                }
                if let fingerprint = snapshot.fingerprint {
                    try db.execute(sql: "INSERT INTO app_metadata(key,value) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                                   arguments: ["skydive:\(device):\(sourceRevision)", fingerprint])
                }
                if changed {
                    // Refresh observers and cycle costs without invalidating any cached token days.
                    try db.execute(sql: "UPDATE app_metadata SET value=CAST(value AS INTEGER)+1 WHERE key='statistics_revision'")
                }
                try Task.checkCancellation()
                return changed
            }
        }
    }
}
