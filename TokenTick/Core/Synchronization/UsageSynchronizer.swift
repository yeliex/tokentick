import Foundation

public enum SynchronizationScope: String, Codable, Sendable { case all, local, prices, api, remote }
public enum SynchronizationStage: String, Sendable {
    case scanning, prices, repricing, api, statistics
}
public struct SynchronizationProgress: Sendable {
    public let stage: SynchronizationStage
    public let scan: ScanProgress?
    public init(stage: SynchronizationStage, scan: ScanProgress?) { self.stage = stage; self.scan = scan }
}

public struct SynchronizationReport: Codable, Sendable {
    public let scope: SynchronizationScope
    public let startedAt: Double
    public var finishedAt: Double?
    public var scan: ScanReport?
    public var prices: PriceSyncReport?
    public var reprice: RepriceReport?
    public var api: APISyncReport?
    public var statistics: StatisticsRebuildReport?
    public var issues: [String] = []
}

/// Shared app and CLI synchronization; a source failure does not discard other committed results.
public struct UsageSynchronizer: Sendable {
    public let store: UsageStore
    public init(store: UsageStore) { self.store = store }

    public func synchronize(scope: SynchronizationScope = .all,
                            trigger: String = "cli",
                            codexHome: URL = LocalUsageScanner.defaultCodexHome,
                            codexExecutable: URL? = nil,
                            localDirectories: [String]? = nil,
                            onProgress: (@Sendable (SynchronizationProgress) -> Void)? = nil,
                            onCurrentLimits: (@Sendable (CurrentLimitSnapshot?, String?) async -> Void)? = nil,
                            onAPIFailure: (@Sendable () async -> Void)? = nil,
                            onDiagnostic: (@Sendable (SynchronizationDiagnostic) -> Void)? = nil) async throws -> SynchronizationReport {
        let task = ActivityLog.detached(priority: .utility) {
            let operation = "sync." + scope.rawValue
            let started = ProcessInfo.processInfo.systemUptime
            ActivityLog.record(operation, result: "started", reason: trigger)
            var outcome = "failure"
            defer {
                ActivityLog.record(operation, result: Task.isCancelled ? "cancelled" : outcome,
                                   durationMS: Int((ProcessInfo.processInfo.systemUptime - started) * 1000))
            }
            var report = SynchronizationReport(scope: scope, startedAt: Date().timeIntervalSince1970)
            if scope == .all || scope == .api || scope == .remote {
                onProgress?(SynchronizationProgress(stage: .api, scan: nil))
            }
            // Only a full sync has both a live limits request and a local scan.
            let account = scope == .all ? AsyncStream<(login: CodexLoginStamp, id: String?)>.makeStream() : nil
            try await withThrowingTaskGroup(of: SynchronizationReport.self) { group in
                group.addTask {
                    defer { account?.continuation.finish() }
                    var report = SynchronizationReport(scope: scope, startedAt: Date().timeIntervalSince1970)
                    if scope == .all || scope == .api || scope == .remote {
                        do {
                            let result = try await CodexAPIClient.synchronize(store: store, executable: codexExecutable, codexHome: codexHome,
                                onAccountID: { login, id in account?.continuation.yield((login, id)) },
                                onCurrentLimits: onCurrentLimits, onFailure: {
                                    if let onAPIFailure { await onAPIFailure() }
                                    else { await onCurrentLimits?(nil, nil) }
                                }, onDiagnostic: onDiagnostic)
                            report.api = result
                            if !result.accountAvailable {
                                onDiagnostic?(SynchronizationDiagnostic(operation: "api.account", reason: "missing_account", warning: true))
                                report.issues.append(String(localized: "The server did not provide a verifiable account identity.", bundle: .module)) }
                        } catch {
                            try Task.checkCancellation()
                            report.issues.append(String(localized: "Server: \(error.localizedDescription)", bundle: .module))
                        }
                    }
                    return report
                }
                group.addTask {
                    var report = SynchronizationReport(scope: scope, startedAt: Date().timeIntervalSince1970)
                    if scope == .all || scope == .local {
                        onProgress?(SynchronizationProgress(stage: .scanning, scan: nil))
                        let scanStart = ProcessInfo.processInfo.systemUptime
                        defer {
                            ActivityLog.record("sync.scan", result: Task.isCancelled ? "cancelled" : (report.scan == nil ? "failure" : "completed"),
                                               durationMS: Int((ProcessInfo.processInfo.systemUptime - scanStart) * 1000),
                                               count: report.scan?.scannedFiles)
                        }
                        do {
                            var scanner = LocalUsageScanner(store: store)
                            if let account {
                                scanner.resolveAccount = {
                                    var iterator = account.stream.makeAsyncIterator()
                                    let identity = await iterator.next()
                                    try Task.checkCancellation()
                                    if let identity, identity.login != CodexLoginStamp(home: codexHome) {
                                        throw CodexAPIError.accountChanged
                                    }
                                    return DeviceAccount(id: identity?.id, email: nil)
                                }
                            }
                            report.scan = try await scanner.scan(codexHome: codexHome, directories: localDirectories,
                                codexExecutable: codexExecutable) { progress in
                                onProgress?(SynchronizationProgress(stage: .scanning, scan: progress))
                            }
                            if case .failure(let error) = report.scan?.accountLookup, !Task.isCancelled {
                                let reason = DeviceSyncService.failureReason(error)
                                if reason != "cancelled" {
                                    onDiagnostic?(SynchronizationDiagnostic(operation: "sync.account_fallback", reason: reason, warning: true))
                                }
                            }
                            if let count = report.scan?.issueCount, count > 0 {
                                for (reason, count) in report.scan?.diagnosticCounts.sorted(by: { $0.key < $1.key }) ?? [] {
                                    let sample = report.scan?.diagnosticSamples[reason]
                                    let message = sample.map { "\($0.fileName)" + ($0.line.map { ":\($0)" } ?? "") + ": \($0.message)" }
                                    onDiagnostic?(SynchronizationDiagnostic(operation: "sync.logs", reason: reason, count: count, errorMessage: message))
                                }
                                report.issues.append(String(localized: "Log scan issues: \(count). Successfully collected data was kept.", bundle: .module)) }
                        } catch {
                            try Task.checkCancellation()
                            onDiagnostic?(SynchronizationDiagnostic(error: error, operation: "sync.logs"))
                            report.issues.append(String(localized: "Logs: \(error.localizedDescription)", bundle: .module))
                        }
                    }
                    try Task.checkCancellation()
                    return report
                }
                for try await result in group {
                    if let api = result.api { report.api = api }
                    if let scan = result.scan { report.scan = scan }
                    report.issues.append(contentsOf: result.issues)
                }
            }
            try Task.checkCancellation()
            if scope == .all || scope == .prices || scope == .remote {
                onProgress?(SynchronizationProgress(stage: .prices, scan: nil))
                let priceStart = ProcessInfo.processInfo.systemUptime
                defer {
                    ActivityLog.record("sync.prices", result: report.prices == nil ? "failure" : "success",
                                       reason: report.prices?.alreadySynced == true ? "already_synced" : nil,
                                       durationMS: Int((ProcessInfo.processInfo.systemUptime - priceStart) * 1000))
                }
                do {
                    let prices = try await PriceSynchronizer(store: store).synchronize()
                    report.prices = prices
                } catch {
                    try Task.checkCancellation()
                    onDiagnostic?(SynchronizationDiagnostic(error: error, operation: "sync.prices"))
                    report.issues.append(String(localized: "Prices: \(error.localizedDescription)", bundle: .module))
                }
            }
            try Task.checkCancellation()
            // Bundled and stored prices allow repricing even when today's network request fails.
            if scope != .api {
                do {
                    if try store.needsRepricing() {
                        onProgress?(SynchronizationProgress(stage: .repricing, scan: nil))
                        let repriceStart = ProcessInfo.processInfo.systemUptime
                        defer {
                            ActivityLog.record("sync.repricing", result: report.reprice == nil ? "failure" : "success",
                                               durationMS: Int((ProcessInfo.processInfo.systemUptime - repriceStart) * 1000),
                                               count: report.reprice?.examined)
                        }
                        report.reprice = try store.repriceUsage(onlyMissing: true)
                        if let count = report.reprice?.invalidUsage, count > 0 {
                            onDiagnostic?(SynchronizationDiagnostic(operation: "sync.repricing", reason: "invalid_usage", count: count))
                        }
                        if let count = report.reprice?.overflow, count > 0 {
                            onDiagnostic?(SynchronizationDiagnostic(operation: "sync.repricing", reason: "amount_overflow", count: count))
                        }
                    }
                } catch {
                    try Task.checkCancellation()
                    onDiagnostic?(SynchronizationDiagnostic(error: error, operation: "sync.repricing"))
                    report.issues.append(String(localized: "Pricing: \(error.localizedDescription)", bundle: .module))
                }
            }
            try Task.checkCancellation()
            onProgress?(SynchronizationProgress(stage: .statistics, scan: nil))
            let statisticsStart = ProcessInfo.processInfo.systemUptime
            do {
                let statistics = try store.rebuildStatistics(onlyIfNeeded: true)
                report.statistics = statistics
                if statistics.rebuilt {
                    ActivityLog.record("sync.statistics", result: "rebuilt",
                                       durationMS: Int((ProcessInfo.processInfo.systemUptime - statisticsStart) * 1000),
                                       count: statistics.rows)
                }
            } catch {
                try Task.checkCancellation()
                ActivityLog.record("sync.statistics", result: "failure",
                                   durationMS: Int((ProcessInfo.processInfo.systemUptime - statisticsStart) * 1000))
                onDiagnostic?(SynchronizationDiagnostic(error: error, operation: "sync.statistics"))
                report.issues.append(String(localized: "Statistics: \(error.localizedDescription)", bundle: .module))
            }
            try Task.checkCancellation()
            report.finishedAt = Date().timeIntervalSince1970
            try store.saveSynchronizationReport(report)
            outcome = report.issues.isEmpty ? "success" : "issues"
            return report
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
