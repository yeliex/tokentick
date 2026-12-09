import Foundation

/// Own the parser and pending batch independently of how source bytes are obtained.
struct RolloutScan {
    private var parser: RolloutParser
    private var usages: [CollectedUsage] = []
    private var limits: [CurrentLimitSnapshot] = []
    private var turnsWithPlans = Set<String>()
    private var modelBackfills: [RolloutParser.ModelBackfill] = []
    private var compactions: [(turn: String, response: String)] = []
    private var checkedAccount = false
    private(set) var line: Int
    private(set) var offset: UInt64
    private(set) var pendingLines = 0
    var batchReady: Bool { pendingLines >= 512 }
    var inheritedEvents: Int { parser.inheritedEvents }

    init(identity: RolloutIdentity, cursor: ScanCursor? = nil, accountID: String? = nil) {
        parser = RolloutParser(state: cursor?.state ?? RolloutParserState(), identity: identity)
        if parser.state.accountID == nil { parser.state.accountID = accountID }
        line = cursor?.line ?? 0
        offset = cursor?.offset ?? 0
    }

    mutating func consume(_ data: Data, endingAt offset: UInt64, report: inout ScanReport) throws {
        let previousState = parser.state
        do {
            if let usage = try parser.consume(data, line: line + 1) {
                usages.append(usage)
                if usage.hasPlan, let turn = usage.turnID { turnsWithPlans.insert(turn) }
            }
            if let backfill = parser.modelBackfill { modelBackfills.append(backfill) }
            if let compaction = parser.compaction { compactions.append(compaction) }
            if let current = parser.currentLimits {
                if current.historyExclusion == nil, current.knownPlanType != nil, let turn = current.turnID {
                    turnsWithPlans.insert(turn)
                }
                if current.windows.contains(where: { $0.durationMinutes == 10_080 }) { limits.append(current) }
                if current.historyExclusion == nil,
                   report.currentLimits.map({ current.observedAt > $0.observedAt }) ?? true { report.currentLimits = current }
            }
            line += 1
            self.offset = offset
            pendingLines += 1
        } catch {
            parser.state = previousState
            throw error
        }
    }

    mutating func shouldResolveAccount(report: ScanReport) -> Bool {
        guard !checkedAccount, parser.state.accountID == nil else { return false }
        checkedAccount = !usages.isEmpty || limits.contains { $0.historyExclusion == nil }
            || (report.currentLimits?.fileName == parser.identity.fileName && report.currentLimits?.windows.isEmpty == false)
        return checkedAccount
    }

    mutating func applyAccountFallback(_ accountID: String, report: inout ScanReport) {
        parser.state.accountID = accountID
        for index in usages.indices { usages[index].accountID = accountID }
        for index in limits.indices { limits[index].accountID = accountID }
        if report.currentLimits?.fileName == parser.identity.fileName { report.currentLimits?.accountID = accountID }
    }

    /// The caller prepares hashes immediately before this transaction. Failed commits keep the pending batch.
    mutating func commit(store: UsageStore, identity: RolloutIdentity, url: URL,
                         checkpoint: FileSnapshot, report: inout ScanReport, device: String = "local",
                         sourceRevision: Int = 0, priority: DevicePriority = DevicePriority()) throws {
        try store.commitScan(usages, device: device, sourceRevision: sourceRevision, priority: priority, limits: limits, turnsWithPlans: turnsWithPlans, modelBackfills: modelBackfills, identity: identity, url: url, line: line, offset: offset,
                             file: checkpoint, state: &parser.state, report: &report, compactions: compactions)
        usages.removeAll(keepingCapacity: true)
        limits.removeAll(keepingCapacity: true)
        turnsWithPlans.removeAll(keepingCapacity: true)
        modelBackfills.removeAll(keepingCapacity: true)
        compactions.removeAll(keepingCapacity: true)
        pendingLines = 0
    }
}
