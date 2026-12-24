import Foundation
import Observation
import TokenTickCore
import TokenTickTelemetry

enum WeekRange: String {
    case lastSevenDays, cycle, thisWeek

    var title: String {
        switch self {
        case .lastSevenDays: String(localized: "7 days")
        case .cycle: String(localized: "Cycle")
        case .thisWeek: String(localized: "This week")
        }
    }
}

struct OverviewUsageRequest: Hashable {
    let period: OverviewPeriod
    let revision: Int
    let cloudRevision: Int?
    let query: UsageQuery
    let selection: UsageQuery
    let sections: OverviewReport.Sections
    let source: UsageSourceScope

    func covers(_ other: Self) -> Bool {
        revision == other.revision && cloudRevision == other.cloudRevision && source == other.source
            && query == other.query && sections.rawValue >= other.sections.rawValue
    }
}

@MainActor @Observable
final class ApplicationModel {
    private(set) var store: UsageStore?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var automatic: AutomaticSyncController?
    @ObservationIgnored private var cloudMonitor: Task<Void, Never>?
    @ObservationIgnored private var cloudSchedule = CloudUsageSchedule()
    private var started = false
    let storage = CodexStorageModel()
    let devices = RemoteDevicesModel()
    var selectedAccount: UsageAccountScope = .all
    var cloudUsageEnabled = UserDefaults.standard.bool(forKey: "cloudUsageEnabled") {
        didSet {
            guard cloudUsageEnabled != oldValue else { return }
            UserDefaults.standard.set(cloudUsageEnabled, forKey: "cloudUsageEnabled")
            cloudSchedule = CloudUsageSchedule()
            configureCloudSync()
            if !cloudUsageEnabled { validateLocalAccountSelection() }
        }
    }
    private var preferredUsageSource = UserDefaults.standard.string(forKey: "usageSource")
        .flatMap(UsageSourceScope.init(rawValue:)) ?? .combined
    var selectedUsageSource: UsageSourceScope {
        get { cloudUsageEnabled ? preferredUsageSource : .local }
        set {
            preferredUsageSource = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: "usageSource")
        }
    }

    private func validateLocalAccountSelection() {
        guard let store, case .account(let id) = selectedAccount, id != currentLimits?.accountID else { return }
        Task {
            do {
                let localAccounts = try await Task.detached(priority: .utility) {
                    try store.usageAccountIDs(includeCloud: false)
                }.value
                if !cloudUsageEnabled, selectedAccount == .account(id), id != currentLimits?.accountID,
                   !localAccounts.contains(id) { selectedAccount = .all }
            } catch { AppTelemetry.capture(error, operation: "overview.accounts") }
        }
    }
    private var preferredWeekRange = UserDefaults.standard.string(forKey: "usageWeekRange")
        .flatMap(WeekRange.init(rawValue:)) ?? .lastSevenDays
    private(set) var usageAsOf = Date()

    func updateUsageTime() {
        let now = Date()
        if !Calendar.current.isDate(now, equalTo: usageAsOf, toGranularity: .minute) { usageAsOf = now }
    }

    func reloadUsage() {
        usageAsOf = Date()
        usageRefreshID += 1
    }

    func menuOpened() {
        updateUsageTime()
        automatic?.menuOpened()
    }

    var visibleOverviewPeriod: OverviewPeriod?
    private var overviewUsage: [OverviewPeriod: (request: OverviewUsageRequest, report: OverviewReport)] = [:]
    @ObservationIgnored private var overviewQueries: [OverviewPeriod: (request: OverviewUsageRequest, task: Task<Void, Error>)] = [:]

    private struct CycleKey: Equatable {
        let account: String
        let reset: Int64
        let apiReset: Int64?
        let loginGeneration: Int
        let refresh: Int
    }
    @ObservationIgnored private var cycleCache: (key: CycleKey, cycle: CurrentWeeklyCycle?)?
    @ObservationIgnored private var cycleExpiryTask: Task<Void, Never>?

    func currentWeeklyCycle(for scope: UsageAccountScope) -> CurrentWeeklyCycle? {
        guard let account = currentLimits?.accountID, let reset = currentWeeklyWindow(for: scope)?.resetsAt,
              let store else { return nil }
        let apiReset = limitSession.confirmedWeeklyReset
        let key = CycleKey(account: account, reset: reset, apiReset: apiReset,
                           loginGeneration: limitSession.generation, refresh: refreshID)
        let now = Date().timeIntervalSince1970
        if cycleCache?.key != key {
            let cycle = store.currentWeeklyCycle(accountID: account, resetsAt: reset, apiConfirmedReset: apiReset, now: now)
            cycleCache = (key, cycle)
            cycleExpiryTask?.cancel()
            if let until = cycle?.provisionalUntil {
                // The old deadline can pass before the next API refresh, even while Plan Usage stays open.
                cycleExpiryTask = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(until - now)) }
                    catch { return }
                    self?.usageAsOf = Date()
                }
            }
        }
        guard let cycle = cycleCache?.cycle else { return nil }
        if let until = cycle.provisionalUntil, until <= max(now, usageAsOf.timeIntervalSince1970) { return nil }
        return cycle
    }

    private var currentCycle: CurrentWeeklyCycle? {
        currentWeeklyCycle(for: selectedAccount)
    }
    var weekRange: WeekRange {
        preferredWeekRange == .cycle && currentCycle == nil ? .lastSevenDays : preferredWeekRange
    }
    func advanceWeekRange() {
        switch weekRange {
        case .lastSevenDays: preferredWeekRange = currentCycle == nil ? .thisWeek : .cycle
        case .cycle: preferredWeekRange = .thisWeek
        case .thisWeek: preferredWeekRange = .lastSevenDays
        }
        UserDefaults.standard.set(preferredWeekRange.rawValue, forKey: "usageWeekRange")
    }

    func overviewQuery(for period: OverviewPeriod) -> UsageQuery {
        let timezone = status?.timezone ?? TimeZone.current.identifier
        var query = period.query(now: usageAsOf, timezone: timezone)
        query.account = selectedAccount
        guard period == .week else { return query }
        switch weekRange {
        case .lastSevenDays: break
        case .thisWeek:
            var calendar = Calendar(identifier: .iso8601)
            calendar.timeZone = TimeZone(identifier: timezone) ?? .current
            query.filters.occurredFrom = calendar.dateInterval(of: .weekOfYear, for: usageAsOf)!.start.timeIntervalSince1970
        case .cycle:
            if let cycle = currentCycle {
                query.account = .account(cycle.accountID)
                query.filters.occurredFrom = cycle.startedAt
                query.filters.occurredBefore = Double(cycle.resetsAt)
                query.filters.usesCycleTurnDates = true
            }
        }
        return query
    }

    func overviewUsageRequest(for period: OverviewPeriod, sections: OverviewReport.Sections) -> OverviewUsageRequest {
        let query = overviewQuery(for: period)
        var selection = query
        // Keep the previous report through rolling updates, but never across a different account, day, or cycle.
        if !query.filters.usesCycleTurnDates {
            selection.filters.occurredBefore = nil
            if period != .day && !(period == .week && weekRange == .thisWeek) {
                selection.filters.occurredFrom = nil
            }
        }
        let source = selectedUsageSource
        return OverviewUsageRequest(period: period, revision: usageRefreshID,
                                    cloudRevision: source == .local ? nil : cloudUsageRevision, query: query,
                                    selection: selection, sections: sections, source: source)
    }

    func overviewUsageReport(for request: OverviewUsageRequest, keepPreviousCycle: Bool = false) -> OverviewReport? {
        guard let cached = overviewUsage[request.period],
              cached.request.source == request.source,
              cached.request.sections.rawValue >= request.sections.rawValue else { return nil }
        if cached.request.selection == request.selection { return cached.report }
        // The menu labels the old cycle with its own dates until the new result is ready.
        guard keepPreviousCycle, cached.request.query.filters.usesCycleTurnDates, request.query.filters.usesCycleTurnDates,
              cached.request.query.account == request.query.account, cached.request.query.timezone == request.query.timezone else { return nil }
        return cached.report
    }

    func loadOverviewUsage(_ request: OverviewUsageRequest) async throws {
        let period = request.period
        guard !Task.isCancelled, let store,
              request == overviewUsageRequest(for: period, sections: request.sections) else { return }
        if overviewUsage[period]?.request.covers(request) == true { return }
        if let active = overviewQueries[period], active.request.covers(request) {
            return try await active.task.value
        }
        overviewQueries[period]?.task.cancel()
        let task = Task { [self] in
            let worker = Task.detached(priority: request.sections == .all ? .userInitiated : .utility) {
                try store.overviewReport(period: period, query: request.query, sections: request.sections, source: request.source)
            }
            defer {
                if overviewQueries[period]?.request == request { overviewQueries[period] = nil }
            }
            let report = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            try Task.checkCancellation()
            guard request == overviewUsageRequest(for: period, sections: request.sections) else { return }
            if let cached = overviewUsage[period], cached.request.selection == request.selection,
               cached.request.sections == request.sections, cached.report.hasSameContent(as: report) {
                overviewUsage[period]?.request = request
                return
            }
            overviewUsage[period] = (request, report)
        }
        overviewQueries[period] = (request, task)
        try await task.value
    }

    let resetReminders = ResetReminderController()
    var requestedPage: AppPage?
    var isRefreshingAPI = false
    @ObservationIgnored private let displayCache = LocalDisplayCache(onDiagnostic: { AppTelemetry.capture($0) })
    private(set) var isDeletingDeviceData = false
    var isSyncing = false
    var progress: SynchronizationProgress?
    var status: StoreStatus?
    var lastSync: SynchronizationReport?
    var limitSession = CurrentLimitSession()
    var currentLimits: CurrentLimitSnapshot? { limitSession.snapshot }
    var currentLimitEmail: String? { limitSession.accountEmail }
    @ObservationIgnored private var timezoneMonitor: Task<Void, Never>?
    @ObservationIgnored private var loginMonitor: Task<Void, Never>?
    @ObservationIgnored private var loginStamp: CodexLoginStamp?
    var error: String?
    var refreshID = 0
    var usageRefreshID = 0
    private var cloudRevision = 0
    var cloudUsageRevision: Int? { cloudUsageEnabled ? cloudRevision : nil }
    var automaticSyncIssue: String?

    func currentWeeklyWindow(for scope: UsageAccountScope) -> CurrentLimitWindow? {
        guard let snapshot = currentLimits, let account = snapshot.accountID,
              scope == .all || scope == .account(account) else { return nil }
        return snapshot.windows.first { $0.limitID == "codex" && $0.durationMinutes == 10_080 && $0.resetsAt != nil }
    }

    var progressText: String {
        guard let progress else { return String(localized: "Preparing to sync…") }
        switch progress.stage {
        case .scanning:
            if let scan = progress.scan { return String(localized: "Scanning files: \(scan.completedFiles)/\(scan.totalFiles)") }
            return String(localized: "Finding local logs…")
        case .prices: return String(localized: "Updating model prices…")
        case .repricing: return String(localized: "Calculating cost components…")
        case .api: return String(localized: "Loading subscription and limits…")
        case .statistics: return String(localized: "Updating statistics cache…")
        }
    }

    func start() async {
        guard ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else { return }
        guard !started else { return }
        started = true
        await storage.loadCache()
        checkLoginEnvironment()
        if let stamp = loginStamp {
            let cached = await displayCache.api(for: stamp)
            checkLoginEnvironment()
            if loginStamp == stamp, let cached {
                limitSession.restoreCached(cached, now: Date().timeIntervalSince1970)
            }
        }
        error = nil
        do {
            let environment = ProcessInfo.processInfo.environment
            let database = environment["TOKENTICK_DATABASE"].map { URL(fileURLWithPath: $0) } ?? UsageStore.defaultDatabaseURL
            ActivityLog.start(directory: database.deletingLastPathComponent())
            ActivityLog.record("app.launch", result: "started", reason: ApplicationInfo.version)
            #if DEBUG
            let importPreview = environment["TOKENTICK_CLOUD_PREVIEW"] == "1"
            let restorePreviewCycle = (importPreview || environment["TOKENTICK_AUTOSYNC"] == "0")
                && currentWeeklyWindow(for: .all) != nil
            #endif
            store = try await Task.detached(priority: .utility) {
                let store = try UsageStore(databaseURL: database)
                #if DEBUG
                if restorePreviewCycle {
                    // Offline previews can show a cached cycle without starting a local scan.
                    do { try store.restoreWeeklyWindows() }
                    catch { AppTelemetry.capture(error, operation: "limits.restore_cycle") }
                }
                if importPreview {
                    do {
                        let directory = database.deletingLastPathComponent()
                        if let days = try CloudUsageClient.readPreview(directory: directory), let account = days.first?.accountID {
                            try store.saveCloudUsage(accountID: account, days: days, fetchedAt: .now)
                        }
                    } catch {
                        AppTelemetry.capture(error, operation: "cloud_usage.preview")
                    }
                }
                #endif
                return store
            }.value
            await refresh()
            checkLoginEnvironment()
            monitorLoginEnvironment()
            timezoneMonitor = Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: NSNotification.Name.NSSystemTimeZoneDidChange) {
                    guard let self else { return }
                    await self.refresh()
                }
            }
            configureAutomaticSync()
            if let store {
                devices.start(store: store) { [weak self] in
                    guard let self else { return }
                    await self.refresh()
                }
            }
        } catch {
            AppTelemetry.capture(error, operation: "database.open")
            self.error = error.localizedDescription; started = false
        }
    }

    private func configureAutomaticSync() {
        automatic?.stop(); automatic = nil; automaticSyncIssue = nil
        guard store != nil, ProcessInfo.processInfo.environment["TOKENTICK_AUTOSYNC"] != "0" else { return }
        let controller = AutomaticSyncController(app: self)
        automatic = controller
        controller.start()
    }

    private func configureCloudSync() {
        cloudMonitor?.cancel()
        cloudMonitor = nil
        guard cloudUsageEnabled, automatic != nil, let accountID = limitSession.confirmedAccountID else { return }
        cloudMonitor = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                await ActivityLog.$batch.withValue(UUID().uuidString) {
                    await self?.refreshCloudUsage(accountID: accountID)
                }
                let next = CloudUsageSchedule.nextCheck(after: .now)
                do { try await Task.sleep(for: .seconds(next.timeIntervalSinceNow)) } catch { return }
            }
        }
    }

    private func refreshCloudUsage(accountID: String) async {
        let now = Date()
        let operation = "cloud_usage.refresh"
        guard cloudUsageEnabled, let store, accountID == limitSession.confirmedAccountID else {
            ActivityLog.record(operation, result: "skipped", reason: "inactive")
            return
        }
        guard cloudSchedule.beginIfDue(accountID: accountID, now: now) else {
            ActivityLog.record(operation, result: "skipped", reason: "not_due")
            return
        }
        let start = ProcessInfo.processInfo.systemUptime
        ActivityLog.record(operation, result: "started")
        var stage = "cloud_usage.position"
        do {
            let previous = try store.cloudUsageSyncPosition(accountID: accountID)
            let home = LocalUsageScanner.defaultCodexHome
            stage = "cloud_usage.fetch"
            let batch = try await CloudUsageClient.fetch(codexHome: home,
                accountID: accountID, dates: CloudUsageClient.requestRange(now: now, previous: previous),
                onDiagnostic: { AppTelemetry.capture($0) })
            try Task.checkCancellation()
            stage = "cloud_usage.save"
            let write = Task.detached(priority: .utility) {
                try store.saveCloudUsage(accountID: accountID, days: batch.days, fetchedAt: now, through: batch.through)
            }
            let changed = try await withTaskCancellationHandler { try await write.value } onCancel: { write.cancel() }
            if changed { cloudRevision += 1 }
            ActivityLog.record(operation, result: "success", durationMS: Int((ProcessInfo.processInfo.systemUptime - start) * 1_000))
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
            ActivityLog.record(operation, result: cancelled ? "cancelled" : "failure", reason: stage,
                               durationMS: Int((ProcessInfo.processInfo.systemUptime - start) * 1_000))
            // Fetch failures already carry the endpoint and status from the client.
            if !cancelled && stage != "cloud_usage.fetch" {
                AppTelemetry.captureIssue(operation: stage, reason: "database_error", code: (error as NSError).code)
            }
        }
    }

    func synchronize(_ scope: SynchronizationScope = .all, trigger: String = "manual", localDirectories: [String]? = nil) {
        guard !isSyncing, !isDeletingDeviceData, let store else { return }
        if scope == .all { devices.refreshAll() }
        checkLoginEnvironment()
        let limitGeneration = limitSession.generation
        isSyncing = true
        isRefreshingAPI = scope == .all || scope == .api || scope == .remote
        automatic?.started(scope, directories: localDirectories)
        error = nil
        let home = LocalUsageScanner.defaultCodexHome
        syncTask = Task { [self] in
            var localScanSucceeded = false
            defer {
                isRefreshingAPI = false; isSyncing = false; progress = nil; syncTask = nil
                automatic?.finished(localScanSucceeded: localScanSucceeded)
            }
            do {
                lastSync = try await UsageSynchronizer(store: store).synchronize(scope: scope, trigger: trigger, codexHome: home, localDirectories: localDirectories, onProgress: { [weak self] progress in
                    Task { @MainActor in self?.progress = progress }
                }, onCurrentLimits: { [weak self] snapshot, email in
                    guard let self else { return }
                    await self.receiveCurrentLimits(snapshot, email: email, generation: limitGeneration)
                }, onAPIFailure: { [weak self] in
                    await MainActor.run {
                        self?.checkLoginEnvironment()
                        self?.isRefreshingAPI = false
                    }
                }, onDiagnostic: { diagnostic in
                    AppTelemetry.capture(diagnostic)
                })
                localScanSucceeded = lastSync?.scan?.issueCount == 0
                checkLoginEnvironment()
                if limitSession.acceptLog(lastSync?.scan?.currentLimits, generation: limitGeneration,
                                          now: Date().timeIntervalSince1970),
                   let log = lastSync?.scan?.currentLimits {
                    let main = currentLimits?.windows.filter { $0.limitID == "codex" } ?? []
                    if !main.isEmpty, main.allSatisfy({ window in log.windows.contains { $0.id == window.id } }) {
                        automatic?.acceptedLog(observedAt: log.observedAt)
                    }
                }
            } catch is CancellationError { error = String(localized: "Sync canceled. Committed data has been kept.") }
            catch {
                AppTelemetry.capture(error, operation: "synchronization")
                self.error = error.localizedDescription
            }
            await refresh()
        }
    }

    func refreshExpiredLimits(trigger: String) async {
        checkLoginEnvironment()
        // Startup already requests fresh limits when automatic sync is enabled.
        guard automatic != nil || ProcessInfo.processInfo.environment["TOKENTICK_AUTOSYNC"] == "0" else { return }
        guard let snapshot = currentLimits,
              Date().timeIntervalSince1970 - snapshot.observedAt > 900 else { return }
        // The API may have failed while the same sync is still scanning logs.
        await syncTask?.value
        guard !Task.isCancelled else { return }
        checkLoginEnvironment()
        guard let snapshot = currentLimits,
              Date().timeIntervalSince1970 - snapshot.observedAt > 900 else { return }
        synchronize(.api, trigger: trigger)
    }

    func cancelSync() { automatic?.cancelled(); syncTask?.cancel() }

    func removeDevice(_ device: RemoteDevice, deleteUsage: Bool) async throws {
        guard !isDeletingDeviceData else { return }
        guard deleteUsage else {
            try await devices.remove(device, deleteUsage: false)
            return
        }
        isDeletingDeviceData = true
        defer {
            isDeletingDeviceData = false
            devices.resumeCollection()
            automatic?.finished(localScanSucceeded: false)
        }
        // Deletion invalidates other sources' cursors. Wait for every in-flight commit first.
        let local = syncTask
        local?.cancel()
        await devices.pauseCollection()
        await local?.value
        try Task.checkCancellation()
        try await devices.remove(device, deleteUsage: true)
        automatic?.sourceDataInvalidated()
    }

    private func receiveCurrentLimits(_ snapshot: CurrentLimitSnapshot?, email: String?, generation: Int) async {
        checkLoginEnvironment()
        isRefreshingAPI = false
        guard generation == limitSession.generation else { return }
        let previousAccount = limitSession.confirmedAccountID
        let memberChanged = limitSession.isDifferentMember(accountID: snapshot?.accountID, email: email)
        let accepted = limitSession.acceptAPI(snapshot, email: email, generation: generation, now: Date().timeIntervalSince1970)
        if previousAccount != limitSession.confirmedAccountID { configureCloudSync() }
        if accepted, let snapshot {
            if memberChanged { resetReminders.invalidate() }
            automatic?.confirmedLimits(snapshot)
            await resetReminders.receive(snapshot)
        } else if limitSession.snapshot == nil {
            automatic?.confirmedLimits(nil)
            resetReminders.invalidate()
        }
        checkLoginEnvironment()
        guard generation == limitSession.generation else { return }
        if accepted, let snapshot, let stamp = loginStamp {
            await displayCache.saveAPI(snapshot, login: stamp)
        } else if limitSession.snapshot == nil {
            await displayCache.clearAPI()
        }
    }

    @discardableResult private func checkLoginEnvironment() -> Bool {
        let home = LocalUsageScanner.defaultCodexHome
        let stamp = CodexLoginStamp(home: home)
        guard stamp != loginStamp else { return false }
        loginStamp = stamp
        limitSession.invalidate()
        configureCloudSync()
        resetReminders.invalidate()
        automatic?.loginChanged()
        return true
    }

    private func monitorLoginEnvironment() {
        loginMonitor?.cancel()
        loginMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self else { return }
                self.checkLoginEnvironment()
            }
        }
    }

    func refresh() async {
        guard let store else { return }
        do {
            let result = try await Task.detached(priority: .utility) {
                let zone = TimeZone.autoupdatingCurrent
                if try store.statisticsTimezone() != zone.identifier {
                    try store.setStatisticsTimezone(zone.identifier)
                }
                // Usage queries can repair the cache; reload status after that repair completes.
                let date = Date().formatted(Date.ISO8601FormatStyle(timeZone: zone).year().month().day().dateSeparator(.dash))
                _ = try store.usageReport(UsageQuery(grouping: .total, fromDate: date, throughDate: date))
                let status = try store.status()
                return (status, try store.lastSynchronizationReport())
            }.value
            if status?.factsRevision != result.0.factsRevision || status?.timezone != result.0.timezone {
                usageRefreshID += 1
                usageAsOf = Date()
            }
            status = result.0
            lastSync = result.1
            refreshID += 1
            await devices.refreshCollectionDates()
        } catch {
            AppTelemetry.capture(error, operation: "database.refresh")
            self.error = error.localizedDescription
        }
    }

}

extension AppTelemetry {
    static func capture(_ diagnostic: SynchronizationDiagnostic) {
        guard !diagnostic.isCancellation else { return }
        captureIssue(operation: diagnostic.operation, reason: diagnostic.reason, errorType: diagnostic.errorType,
                     code: diagnostic.code, count: diagnostic.count, warning: diagnostic.warning,
                     rpcMethod: diagnostic.rpcMethod, durationMilliseconds: diagnostic.durationMilliseconds,
                     decodingFailure: diagnostic.decodingFailure, errorMessage: diagnostic.errorMessage)
    }
}
