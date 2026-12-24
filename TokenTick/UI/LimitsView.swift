import TokenTickTelemetry
import SwiftUI
import Observation
import TokenTickCore

@MainActor @Observable
final class LimitsPageState {
    var period = UsagePeriod.all
    var customFrom = Date()
    var customThrough = Date()
    var account = UsageAccountScope.all
    var accountOptions: (includeCloud: Bool, ids: [String])?
    var page = 0
    var selectedWindow: String?
    var windows: [WeeklyLimitWindow] = []
    var hasMore = false
    var loadedQuery: LimitQuery?
    var error: String?
    var retry = 0
    var currentUsage: WeeklyCycleUsage?
    var currentUsageError: String?
    var currentUsageLoading = false
    fileprivate var historyCloud: HistoryCloudResult?
}

private struct HistoryCloudCycle: Hashable {
    let id: String
    let account: String
    let start: Double
    let end: Double
}

private struct HistoryCloudResult: Equatable {
    let cycle: HistoryCloudCycle
    let usage: UsageSummary?
    var error: String?
}

struct LimitsView: View {
    @Environment(ApplicationModel.self) private var app
    @Bindable var state: LimitsPageState
    private var timezone: TimeZone { TimeZone(identifier: app.status?.timezone ?? "UTC") ?? .gmt }
    private var criteria: LimitQuery {
        let style = Date.ISO8601FormatStyle(timeZone: timezone).year().month().day().dateSeparator(.dash)
        let dates = state.period == .custom
            ? (state.customFrom.formatted(style), state.customThrough.formatted(style))
            : state.period.dates(timezone: timezone)
        return LimitQuery(timezone: timezone.identifier, fromDate: dates.0, throughDate: dates.1,
                          account: state.account, limitID: "codex")
    }
    private var query: LimitQuery { var value = criteria; value.offset = state.page * 100; return value }
    private struct Request: Hashable { let query: LimitQuery; let refresh: Int; let retry: Int }
    private var request: Request { Request(query: query, refresh: app.refreshID, retry: state.retry) }
    private var accountRefresh: [Int?] { [app.refreshID, app.usageRefreshID, app.cloudUsageRevision] }
    private var currentWindow: CurrentLimitWindow? {
        app.currentWeeklyWindow(for: state.account)
    }
    private var currentSelection: String? {
        currentWindow.flatMap { _ in app.currentLimits?.accountID.map { "current:" + $0 } }
    }
    private var currentCycle: CurrentWeeklyCycle? {
        app.currentWeeklyCycle(for: state.account)
    }
    private struct CurrentRequest: Hashable {
        let cycle: CurrentWeeklyCycle?
        let refresh: Int
        let usageRefresh: Int
        let cloudRevision: Int?
        let retry: Int
    }
    private var currentRequest: CurrentRequest {
        CurrentRequest(cycle: currentCycle, refresh: app.refreshID,
                       usageRefresh: app.usageRefreshID, cloudRevision: app.cloudUsageRevision, retry: state.retry)
    }
    private var currentUsage: WeeklyCycleUsage? {
        guard let cycle = currentCycle, let usage = state.currentUsage,
              usage.local.accountID == cycle.accountID, usage.local.startedAtInferred == cycle.startedAt,
              usage.local.scheduledResetAt == cycle.resetsAt else { return nil }
        return usage
    }
    private struct HistoryCloudRequest: Hashable {
        let cycle: HistoryCloudCycle
        let usageRefresh: Int
        let cloudRevision: Int
        let retry: Int
    }
    private var historyCloudRequest: HistoryCloudRequest? {
        guard let cloudRevision = app.cloudUsageRevision, let window = selectedHistoryWindow,
              let account = window.accountID else { return nil }
        return HistoryCloudRequest(cycle: HistoryCloudCycle(id: window.id, account: account, start: window.startedAtInferred, end: window.endsAt),
                                   usageRefresh: app.usageRefreshID, cloudRevision: cloudRevision, retry: state.retry)
    }
    private var accounts: [String]? {
        guard let options = state.accountOptions, options.includeCloud == app.cloudUsageEnabled else { return nil }
        return options.ids
    }
    private var historyWindows: [WeeklyLimitWindow] {
        guard state.loadedQuery == query else { return [] }
        return state.windows.filter { window in
            guard let reset = currentWindow?.resetsAt else { return true }
            return window.accountID != app.currentLimits?.accountID || abs(window.scheduledResetAt - reset) > 60
        }
    }
    private var selectedHistoryWindow: WeeklyLimitWindow? {
        historyWindows.first { $0.id == state.selectedWindow }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Spacer()
                UsageDateFilter(period: $state.period, from: $state.customFrom, through: $state.customThrough,
                                periods: [.month, .quarter, .year, .all], timezone: timezone)
                if let accounts {
                    AccountScopeControl(account: $state.account, accounts: accounts,
                                        currentAccount: app.currentLimits?.accountID)
                }
            }
            if let error = state.error, currentWindow == nil {
                ContentUnavailableView {
                    Label(String(localized: "Unable to load limit history"), systemImage: "exclamationmark.triangle")
                } description: { Text(error) } actions: { Button(String(localized: "Retry")) { state.retry += 1 } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if state.loadedQuery != query && currentWindow == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if historyWindows.isEmpty && currentWindow == nil {
                ContentUnavailableView {
                    Label(String(localized: "No limit history yet"), systemImage: "calendar")
                } actions: {
                    if state.period != .all || state.account != .all {
                        Button(String(localized: "Show all records")) { state.period = .all; state.account = .all }
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(alignment: .top, spacing: 20) {
                    VStack(spacing: 12) {
                        List(selection: $state.selectedWindow) {
                            if let window = currentWindow, let selection = currentSelection {
                                TimelineView(.periodic(from: .now, by: 60)) { context in
                                    VStack(alignment: .leading, spacing: 9) {
                                        HStack(spacing: 6) {
                                            Text(String(localized: "Current cycle"))
                                            if let usage = currentUsage {
                                                Text("•").foregroundStyle(.tertiary)
                                                Text(shortDate(usage.local.startedAtInferred))
                                            }
                                        }.font(.callout.weight(.medium))
                                        HStack {
                                            if let reset = window.resetsAt {
                                                Text(Double(reset) <= context.date.timeIntervalSince1970
                                                     ? String(localized: "Waiting for limit reset")
                                                     : String(localized: "Expected reset: \(shortDate(Double(reset)))"))
                                            }
                                            Spacer()
                                            Text(window.usedPercent.formatted(.number.precision(.fractionLength(0...1))) + "%")
                                                .monospacedDigit()
                                        }.font(.caption).foregroundStyle(.secondary)
                                        ProgressView(value: min(100, max(0, window.usedPercent)), total: 100).tint(.primary).opacity(0.65)
                                    }.padding(.vertical, 9)
                                }.tag(selection)
                            }
                            if let error = state.error {
                                Text(error).font(.caption).foregroundStyle(.secondary)
                                Button(String(localized: "Retry")) { state.retry += 1 }
                            } else if state.loadedQuery != query {
                                ProgressView()
                            }
                            ForEach(historyWindows) { window in
                                VStack(alignment: .leading, spacing: 9) {
                                    HStack {
                                        Text(shortDate(window.startedAtInferred))
                                        Text("—").foregroundStyle(.tertiary)
                                        Text(shortDate(Double(window.endsAt)))
                                    }.font(.callout.weight(.medium))
                                    if Set((accounts ?? []) + [app.currentLimits?.accountID].compactMap { $0 }).count > 1 {
                                        Text(window.observedAccountIDs.map { id in
                                            id == app.currentLimits?.accountID ? String(localized: "Current account") : String(localized: "Account · ") + String(id.suffix(8))
                                        }.joined(separator: "、"))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    HStack {
                                        Text(window.endsAt > Date().timeIntervalSince1970 ? String(localized: "Active") : String(localized: "Ended"))
                                        if window.resetKind == "early" { Text(String(localized: "· Early reset")) }
                                        Spacer()
                                        Text(window.lastUsedPercent.map { $0.formatted(.number.precision(.fractionLength(0...1))) + "%" } ?? "—")
                                            .monospacedDigit()
                                    }.font(.caption).foregroundStyle(.secondary)
                                    if let percent = window.lastUsedPercent {
                                        ProgressView(value: min(100, max(0, percent)), total: 100).tint(.primary).opacity(0.65)
                                    } else {
                                        Text(String(localized: "Inconsistent usage records")).font(.caption).foregroundStyle(.secondary)
                                    }
                                }.padding(.vertical, 9).tag(window.id)
                            }
                        }.listStyle(.inset).scrollContentBackground(.hidden)
                        if state.page > 0 || state.hasMore {
                            HStack {
                                Button { state.page -= 1 } label: { Image(systemName: "chevron.left") }
                                    .disabled(state.page == 0).help(String(localized: "Previous"))
                                Spacer()
                                Text(String(localized: "Page \(state.page + 1)")).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button { state.page += 1 } label: { Image(systemName: "chevron.right") }
                                    .disabled(!state.hasMore).help(String(localized: "Next"))
                            }.padding(12)
                        }
                    }.frame(minWidth: 230, idealWidth: 270, maxWidth: 310, maxHeight: .infinity)
                        .background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 18))
                    ScrollView {
                        if let window = currentWindow, state.selectedWindow == currentSelection {
                            WeeklyCycleDetail(window: currentUsage?.local, current: window,
                                              cloud: app.cloudUsageEnabled ? currentUsage?.cloud : nil, timezone: timezone)
                                .padding(.vertical, 8)
                            if currentCycle?.isProvisional == true {
                                Text(String(localized: "Previous cycle awaiting confirmation"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if state.currentUsageLoading && currentUsage == nil { ProgressView() }
                            if let error = state.currentUsageError {
                                Text(error).font(.caption).foregroundStyle(.secondary)
                                Button(String(localized: "Retry")) { state.retry += 1 }
                            }
                        } else if let window = selectedHistoryWindow {
                            let cloud = state.historyCloud.flatMap { $0.cycle == historyCloudRequest?.cycle ? $0 : nil }
                            WeeklyCycleDetail(window: window, current: nil, cloud: cloud?.usage, timezone: timezone)
                                .padding(.vertical, 8)
                            if let error = cloud?.error {
                                Text(error).font(.caption).foregroundStyle(.secondary)
                                Button(String(localized: "Retry")) { state.retry += 1 }
                            }
                        } else {
                            ContentUnavailableView(String(localized: "Select a cycle"), systemImage: "calendar")
                        }
                    }.frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }.padding(.horizontal, 24)
        .padding(.bottom, 24)
        .task(id: request) {
            guard let store = app.store else { return }
            let current = query
            do {
                let result = try await Task.detached(priority: .userInitiated) { try store.weeklyLimitHistory(current) }.value
                guard !Task.isCancelled, current == query else { return }
                if state.windows != result.rows { state.windows = result.rows }
                state.hasMore = result.hasMore
                if state.selectedWindow == nil || (state.selectedWindow != currentSelection && !state.windows.contains(where: { $0.id == state.selectedWindow })) {
                    state.selectedWindow = currentSelection ?? state.windows.first?.id
                }
                state.error = nil
            } catch {
                guard !Task.isCancelled else { return }
                AppTelemetry.capture(error, operation: "limits.query")
                state.error = error.localizedDescription
            }
            state.loadedQuery = current
        }
        .task(id: currentRequest) {
            let current = currentRequest
            let includeCloud = current.cloudRevision != nil
            guard let store = app.store, let cycle = current.cycle else {
                state.currentUsage = nil
                state.currentUsageError = nil
                state.currentUsageLoading = false
                return
            }
            state.currentUsageLoading = true
            state.currentUsageError = nil
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    try store.currentWeeklyCycleUsage(cycle, includeCloud: includeCloud)
                }
                let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled, current == currentRequest else { return }
                if state.currentUsage != result { state.currentUsage = result }
                state.currentUsageError = nil
                state.currentUsageLoading = false
            } catch {
                guard !Task.isCancelled, current == currentRequest else { return }
                AppTelemetry.capture(error, operation: "limits.current")
                state.currentUsageError = error.localizedDescription
                state.currentUsageLoading = false
            }
        }
        .task(id: historyCloudRequest) {
            guard let store = app.store, let request = historyCloudRequest else {
                state.historyCloud = nil
                return
            }
            let cycle = request.cycle
            if state.historyCloud?.cycle == cycle, state.historyCloud?.error != nil {
                state.historyCloud?.error = nil
            }
            do {
                let worker = Task.detached(priority: .utility) {
                    try store.weeklyCycleCloudUsage(accountID: cycle.account, from: cycle.start, before: cycle.end)
                }
                let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled, request == historyCloudRequest else { return }
                let cloud = HistoryCloudResult(cycle: cycle, usage: result)
                if state.historyCloud != cloud { state.historyCloud = cloud }
            } catch {
                guard !Task.isCancelled, request == historyCloudRequest else { return }
                AppTelemetry.capture(error, operation: "limits.history_usage")
                let usage = state.historyCloud.flatMap { $0.cycle == cycle ? $0.usage : nil }
                state.historyCloud = HistoryCloudResult(cycle: cycle, usage: usage, error: error.localizedDescription)
            }
        }
        .task(id: accountRefresh) {
            let refresh = accountRefresh
            let includeCloud = app.cloudUsageEnabled
            guard let store = app.store else { return }
            do {
                let worker = Task.detached(priority: .utility) { try store.usageAccountIDs(includeCloud: includeCloud) }
                let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled, refresh == accountRefresh else { return }
                if !includeCloud, case .account(let id) = state.account,
                   id != app.currentLimits?.accountID, !result.contains(id) {
                    state.account = .all
                }
                if accounts != result { state.accountOptions = (includeCloud, result) }
            } catch {
                guard !Task.isCancelled, refresh == accountRefresh else { return }
                AppTelemetry.capture(error, operation: "limits.filters")
                state.error = error.localizedDescription
            }
        }
        .onChange(of: currentSelection, initial: true) { old, new in
            if state.selectedWindow == nil || state.selectedWindow == old { state.selectedWindow = new ?? historyWindows.first?.id }
        }
        .onChange(of: criteria) { state.page = 0; state.selectedWindow = currentSelection }
        .onChange(of: state.page) {
            if state.selectedWindow != currentSelection { state.selectedWindow = nil }
        }
    }

    private func shortDate(_ timestamp: Double) -> String {
        Date(timeIntervalSince1970: timestamp).formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: timezone))
    }
}

private struct WeeklyCycleDetail: View {
    let window: WeeklyLimitWindow?
    let current: CurrentLimitWindow?
    let cloud: UsageSummary?
    let timezone: TimeZone
    private var percent: Double? { current?.usedPercent ?? window?.lastUsedPercent }
    private var localEstimate: Int64? { window?.knownAmountNanoUSD ?? window?.amountNanoUSD }
    private var localAPIEstimate: Int64? { window?.apiKnownAmountNanoUSD }
    private var hasCloud: Bool { cloud?.reportedTokens != nil || cloud?.knownAmountNanoUSD != nil }
    private func date(_ value: Double) -> String { UsageFormatting.timestamp(value, timezone: timezone) }
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                VStack(alignment: .leading, spacing: 8) {
                    Text(current == nil ? String(localized: "Cycle details") : String(localized: "Current cycle")).font(.title3.weight(.semibold))
                    if let current, let reset = current.resetsAt {
                        let expectedReset = String(localized: "Expected reset: \(date(Double(reset)))")
                        Text(window.map { "\(date($0.startedAtInferred)) — \(expectedReset)" } ?? expectedReset)
                            .font(.caption).foregroundStyle(.secondary)
                        if Double(reset) <= context.date.timeIntervalSince1970 {
                            Text(String(localized: "Waiting for limit reset")).font(.caption).foregroundStyle(.secondary)
                        }
                    } else if let window {
                        Text("\(date(window.startedAtInferred)) — \(date(window.endsAt))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let window, window.resetKind == "early" {
                        Text(String(localized: "Originally scheduled reset: \(date(Double(window.scheduledResetAt)))"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(String(localized: "used")).font(.callout).foregroundStyle(.secondary)
                        Text(percent.map { $0.formatted(.number.precision(.fractionLength(0...1))) + "%" } ?? "—")
                            .font(.system(size: 32, weight: .semibold)).monospacedDigit()
                    }
                    Spacer()
                    if window?.resetKind == "early" {
                        Text(String(localized: "Early reset")).font(.caption).padding(8)
                            .background(.primary.opacity(0.05), in: Capsule())
                    }
                }
                if let percent {
                    ProgressView(value: min(100, max(0, percent)), total: 100).tint(.primary)
                }
                Divider().padding(.vertical, 4)
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(hasCloud ? "Tokens" : String(localized: "Local tokens")).font(.caption).foregroundStyle(.secondary)
                        Text(UsageFormatting.tokens(CloudUsageDay.add(window?.totalTokens, cloud?.reportedTokens)))
                            .font(.title3.weight(.semibold))
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 8) {
                        PricingEstimateLabel(title: String(localized: "Subscription estimate")).font(.caption)
                        let estimate = UsageSummary.combinedEstimate(local: localEstimate, cloudAmount: cloud?.knownAmountNanoUSD)
                        Text(UsageFormatting.money(estimate)).font(.title3.weight(.semibold))
                        APIAmountNote(estimate: estimate, api: UsageSummary.combinedEstimate(local: localAPIEstimate, cloudAmount: cloud?.knownAmountNanoUSD), showsEqualAmount: true)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(hasCloud ? String(localized: "Local requests") : String(localized: "Requests"))
                            .font(.caption).foregroundStyle(.secondary)
                        Text(window?.requestCount.map { $0.formatted() } ?? "—").font(.title3.weight(.semibold))
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.monospacedDigit()
                if let cloud, hasCloud {
                    Divider()
                    sourceUsage(cloud)
                }
            }.usageSurface()
        }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sourceUsage(_ cloud: UsageSummary) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 20, verticalSpacing: 9) {
            GridRow {
                Color.clear.frame(height: 0)
                Text("Tokens")
                Text(String(localized: "Subscription estimate"))
            }.font(.caption).foregroundStyle(.secondary)
            GridRow(alignment: .firstTextBaseline) {
                Text(String(localized: "Codex Local")).frame(maxWidth: .infinity, alignment: .leading)
                Text(UsageFormatting.tokens(window?.totalTokens)).monospacedDigit()
                VStack(alignment: .trailing, spacing: 3) {
                    Text(UsageFormatting.money(localEstimate)).monospacedDigit()
                    APIAmountNote(estimate: localEstimate, api: localAPIEstimate, showsEqualAmount: true)
                }
            }
            GridRow(alignment: .firstTextBaseline) {
                Text(String(localized: "Cloud usage")).frame(maxWidth: .infinity, alignment: .leading)
                if let tokens = cloud.reportedTokens {
                    Text(UsageFormatting.tokens(tokens)).monospacedDigit()
                } else {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                }
                if let amount = cloud.knownAmountNanoUSD {
                    Text(UsageFormatting.money(amount)).monospacedDigit()
                }
            }
        }
    }
}
