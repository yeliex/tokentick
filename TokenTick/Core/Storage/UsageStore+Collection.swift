import Foundation
import GRDB

extension UsageStore {
    public func restoreWeeklyWindows() throws {
        // Restore compact evidence from every file before resolving chronological transitions.
        let windows = try pool.read { db in
            let states = try String.fetchAll(db, sql: "SELECT parser_state_json FROM scan_files WHERE parser_state_json IS NOT NULL")
            return states.flatMap { json -> [WeeklyCycleCalculator.Window] in
                guard let state = try? JSONDecoder().decode(RolloutParserState.self, from: Data(json.utf8)),
                      state.version == RolloutParserState.currentVersion else { return [] }
                return state.weeklyWindows ?? []
            }
        }
        weeklyMemory.withLock { memory in
            for window in windows { memory.merge(window) }
        }
    }

    func scanCursor(rolloutID: String, device: String = "local", sourceRevision: Int = 0) throws -> ScanCursor? {
        try pool.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM scan_files WHERE rollout_id = ? AND device = ? AND source_revision = ?", arguments: [rolloutID, device, sourceRevision]),
                  let fileJSON: String = row["file_state_json"], let stateJSON: String = row["parser_state_json"],
                  let file = try? JSONDecoder().decode(FileSnapshot.self, from: Data(fileJSON.utf8)),
                  let state = try? JSONDecoder().decode(RolloutParserState.self, from: Data(stateJSON.utf8)) else { return nil }
            return ScanCursor(path: row["current_path"], line: row["scanned_line"], offset: row["scanned_offset"], file: file, state: state)
        }
    }

    func updateScanPath(rolloutID: String, url: URL, device: String = "local") throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE scan_files SET current_path = ?, last_scanned_at = ? WHERE rollout_id = ? AND device = ?",
                           arguments: [url.path, Date().timeIntervalSince1970, rolloutID, device])
        }
    }

    func commitScan(_ usages: [CollectedUsage], device: String = "local", sourceRevision: Int = 0, priority: DevicePriority = DevicePriority(), limits: [CurrentLimitSnapshot] = [], turnsWithPlans: Set<String> = [], modelBackfills: [RolloutParser.ModelBackfill] = [], identity: RolloutIdentity, url: URL, line: Int, offset: UInt64,
                    file: FileSnapshot, state: inout RolloutParserState, report: inout ScanReport,
                    compactions: [(turn: String, response: String)] = []) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let fileJSON = String(decoding: try encoder.encode(file), as: UTF8.self)
        var savedState = state
        let counts = try weeklyMemory.withLock { memory in
            var updated = memory
            var checkpoint = WeeklyCycleCalculator()
            for window in state.weeklyWindows ?? [] { checkpoint.merge(window) }
            let counts = try pool.write { db in
                let threadID = identity.threadID.uuidString.lowercased()
                var counts = try Self.collectTurns(usages, session: state.session, device: device, priority: priority, db: db)
                for compaction in compactions {
                    try db.execute(sql: """
                        UPDATE usage SET is_context_compaction=1
                        WHERE turn_key=? AND response_id=? AND thread_id=? AND is_context_compaction=0
                        """, arguments: ["turn:" + compaction.turn, compaction.response, threadID])
                    counts.upgraded += db.changesCount
                }
                for turn in turnsWithPlans {
                    // 已有认证日志时，保留套餐证据的优先级；普通轮次无需创建元数据行。
                    try db.execute(sql: "UPDATE app_metadata SET value='plan' WHERE key=? AND value<>'plan'",
                                   arguments: ["turn_auth:\(device):\(threadID):\(turn)"])
                    try Self.applyBillingMode("plan", device: device, thread: threadID, turn: turn, db: db)
                }
                for backfill in modelBackfills {
                    let rows = try Row.fetchAll(db, sql: """
                        UPDATE usage SET model=? WHERE model IS NULL AND turn_key=? AND thread_id=? AND device=?
                            AND rollout_id=? AND source_line>=? AND source_line<? RETURNING *
                        """, arguments: [backfill.model, "turn:" + backfill.turnID, threadID, device,
                            identity.rolloutID.uuidString.lowercased(), backfill.lines.lowerBound, backfill.lines.upperBound])
                    for row in rows { _ = try Self.priceUsage(row, db: db) }
                    counts.upgraded += rows.count
                }
                for snapshot in try Self.acceptedWeeklyLimits(limits, db: db) {
                    checkpoint.consume(snapshot)
                }
                // Retain window summaries, including rejected candidates, so late files can confirm or disprove a reset.
                savedState.weeklyWindows = checkpoint.windows
                updated.windows.removeAll { $0.file == identity.fileName }
                for window in checkpoint.windows { updated.merge(window) }
                let stateJSON = String(decoding: try encoder.encode(savedState), as: UTF8.self)
                // Resolve names from current Codex task metadata rather than guessing projects from paths.
                if let spawn = state.session?.source?.subagent?.thread_spawn,
                   let parentID = spawn.parent_thread_id?.lowercased(), !parentID.isEmpty, parentID != threadID {
                    let nickname = DesktopProjectCatalog.nonemptyName(state.session?.agent_nickname ?? spawn.agent_nickname)
                    try db.execute(sql: """
                        INSERT INTO threads(thread_id,device,parent_thread_id,agent_nickname,project_name)
                        VALUES (?,?,?,?,(SELECT project_name FROM threads WHERE thread_id=? AND device=?))
                        ON CONFLICT(thread_id,device) DO UPDATE SET parent_thread_id=COALESCE(threads.parent_thread_id,excluded.parent_thread_id),
                            agent_nickname=COALESCE(threads.agent_nickname,excluded.agent_nickname),
                            project_name=CASE WHEN threads.parent_thread_id IS NULL THEN excluded.project_name ELSE threads.project_name END
                        WHERE threads.parent_thread_id IS NULL OR (threads.agent_nickname IS NULL AND excluded.agent_nickname IS NOT NULL)
                        """, arguments: [threadID, device, parentID, nickname, parentID, device])
                } else {
                    try db.execute(sql: "INSERT INTO threads(thread_id,device) VALUES (?,?) ON CONFLICT DO NOTHING", arguments: [threadID,device])
                }
                try db.execute(sql: """
                    INSERT INTO scan_files(device, source_revision, rollout_id, thread_id, file_name, current_path, scanned_line, scanned_offset,
                                           last_scanned_at, file_state_json, parser_state_json)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(device, rollout_id) DO UPDATE SET source_revision = excluded.source_revision, thread_id = excluded.thread_id, file_name = excluded.file_name,
                        current_path = excluded.current_path, scanned_line = excluded.scanned_line,
                        scanned_offset = excluded.scanned_offset, last_scanned_at = excluded.last_scanned_at,
                        file_state_json = excluded.file_state_json, parser_state_json = excluded.parser_state_json
                    """, arguments: [device, sourceRevision, identity.rolloutID.uuidString.lowercased(), threadID, identity.fileName, url.path,
                                      line, offset, Date().timeIntervalSince1970, fileJSON, stateJSON])
                return counts
            }
            memory = updated
            return counts
        }
        state = savedState
        report.insertedRequests += counts.inserted
        report.upgradedRequests += counts.upgraded
        report.duplicateRequests += counts.duplicates
    }

}
