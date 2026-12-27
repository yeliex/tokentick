import TokenTickTelemetry
import SwiftUI
import TokenTickCore

extension UsageSourceScope {
    var title: String {
        switch self {
        case .combined: String(localized: "Combined")
        case .local: String(localized: "Usage source: Local", defaultValue: "Local")
        case .cloud: String(localized: "Cloud")
        }
    }
}

struct OverviewView: View {
    @Environment(ApplicationModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Binding var expansion: ConversationExpansion
    @State private var records: UsageDetailSelection?
    @SceneStorage("overview.period") private var storedPeriod = OverviewPeriod.week.rawValue
    private var period: OverviewPeriod { OverviewPeriod(rawValue: storedPeriod) ?? .week }
    @State private var accountOptions: (includeCloud: Bool, ids: [String])?
    @State private var error: String?
    private var timezone: String { app.status?.timezone ?? TimeZone.current.identifier }
    private var request: OverviewUsageRequest { app.overviewUsageRequest(for: period, sections: .all) }
    private var report: OverviewReport? { app.overviewUsageReport(for: request) }
    private var accountOptionsRevision: [Int?] { [app.usageRefreshID, app.cloudUsageRevision] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                CurrentLimitsView()
                usageHeader
                if let error {
                    ContentUnavailableView(String(localized: "Unable to load usage"), systemImage: "exclamationmark.triangle", description: Text(error))
                    Button(String(localized: "Retry")) { app.reloadUsage() }
                } else if report == nil && (app.store != nil || app.error == nil) {
                    ProgressView(String(localized: "Summarizing usage")).frame(maxWidth: .infinity, minHeight: 260)
                } else if let report, let total = report.total {
                    VStack(alignment: .leading, spacing: 22) {
                    HStack(alignment: .top, spacing: 18) {
                        if total.reportedTokens != nil {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Tokens").font(.callout).foregroundStyle(.secondary)
                                Text(UsageFormatting.tokens(total.reportedTokens)).font(.system(size: 34, weight: .semibold)).monospacedDigit()
                                    .help(UsageFormatting.exactTokens(total.reportedTokens)).textSelection(.enabled)
                                if report.source != .cloud {
                                    let requests = total.records.formatted()
                                    let conversations = report.conversationCount.formatted()
                                    let counts = report.source == .local
                                        ? String(localized: "Requests: \(requests) · Conversations: \(conversations)")
                                        : String(localized: "Recorded requests: \(requests) · Conversations: \(conversations)")
                                    if let seconds = total.skydiveSeconds {
                                        let activity = String(localized: "Skydive: \(UsageFormatting.duration(seconds))")
                                        ViewThatFits(in: .horizontal) {
                                            Text(counts + " · " + activity)
                                            Text(counts + "\n" + activity)
                                        }.font(.caption).foregroundStyle(.secondary)
                                    } else {
                                        Text(counts).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        } else if let seconds = total.skydiveSeconds {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(String(localized: "Skydive activity")).font(.callout).foregroundStyle(.secondary)
                                Text(UsageFormatting.duration(seconds)).font(.system(size: 34, weight: .semibold))
                                    .monospacedDigit().textSelection(.enabled)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if report.source != .cloud || total.knownAmountNanoUSD != nil {
                            VStack(alignment: .leading, spacing: 10) {
                                PricingEstimateLabel(title: String(localized: "Estimated cost")).font(.callout)
                                Text(UsageFormatting.money(total.knownAmountNanoUSD)).font(.system(size: 34, weight: .semibold))
                                    .monospacedDigit().textSelection(.enabled)
                                APIAmountNote(estimate: total.knownAmountNanoUSD, api: total.apiKnownAmountNanoUSD)
                                    .textSelection(.enabled)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if report.source == .cloud {
                        if total.inputTokens != nil || total.outputTokens != nil || total.cachedInputTokens != nil {
                            Divider()
                            HStack(alignment: .top, spacing: 24) {
                                if let input = total.inputTokens { tokenPart(String(localized: "Input"), input) }
                                if let output = total.outputTokens { tokenPart(String(localized: "Output"), output) }
                                if let cached = total.cachedInputTokens { tokenPart(String(localized: "Cache read"), cached) }
                            }
                        }
                    } else if total.reportedTokens != nil {
                        Divider()
                        HStack(alignment: .top, spacing: 24) {
                            tokenPart(String(localized: "Input"), total.inputTokens).help(String(localized: "Input includes cache reads and writes. Cache components are not counted twice."))
                            tokenPart(String(localized: "Output"), total.outputTokens).help(String(localized: "Output includes reasoning. Reasoning is not counted twice."))
                            tokenPart(String(localized: "Reasoning"), total.reasoningOutputTokens)
                            tokenPart(String(localized: "Cache read"), total.cachedInputTokens)
                            tokenPart(String(localized: "Cache write"), total.cacheWriteInputTokens)
                        }
                    }
                    }.usageSurface()
                    if period != .day {
                        OverviewChartsView(points: report.trend, hourly: report.hourly, monthly: period == .all, weekly: period == .year,
                                           query: report.query, timezone: report.query.timezone ?? timezone, source: report.source)
                        if report.unknownDateTokens > 0 {
                            Label(String(localized: "\(UsageFormatting.tokens(report.unknownDateTokens)) tokens have no known date and are excluded from the trend."), systemImage: "calendar.badge.exclamationmark")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if report.source != .cloud || !report.models.isEmpty {
                        ModelUsageView(models: report.models, totalTokens: total.totalTokens, modes: report.modes,
                                       apiModes: report.apiModes, efforts: report.efforts, source: report.source)
                    }
                    CodexStorageSummaryView()
                    if report.source != .cloud {
                        recentConversations(report)
                    }
                } else {
                    let message = app.selectedUsageSource == .cloud
                        ? String(localized: "No cloud usage data in the selected period")
                        : String(localized: "No usage in the selected period")
                    ContentUnavailableView(message, systemImage: "chart.bar")
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                if report?.total == nil || error != nil {
                    CodexStorageSummaryView()
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
                .padding(32).frame(maxWidth: 1280).frame(maxWidth: .infinity)
        }
        .sheet(item: $records) { selection in
            UsageRecordsView(destination: selection) { records = nil }
                .frame(width: 800, height: 600)
        }
        .onAppear { app.visibleOverviewPeriod = period }
        .onChange(of: period) { app.visibleOverviewPeriod = period }
        .onDisappear { app.visibleOverviewPeriod = nil }
        .task(id: request) {
            let current = request
            error = nil
            do {
                try await app.loadOverviewUsage(current)
            } catch {
                guard !Task.isCancelled, current == request, !(error is CancellationError) else { return }
                AppTelemetry.capture(error, operation: "overview.query")
                self.error = error.localizedDescription
            }
        }
        .task(id: accountOptionsRevision) {
            guard let store = app.store else { return }
            let revision = accountOptionsRevision
            let includeCloud = app.cloudUsageEnabled
            do {
                let worker = Task.detached(priority: .utility) { try store.usageAccountIDs(includeCloud: includeCloud) }
                let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled, revision == accountOptionsRevision else { return }
                accountOptions = (includeCloud, result)
            } catch {
                guard !Task.isCancelled, revision == accountOptionsRevision else { return }
                AppTelemetry.capture(error, operation: "overview.accounts")
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            app.updateUsageTime()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                app.updateUsageTime()
            }
        }
    }

    private var usageHeader: some View {
        let title = Text(String(localized: "Usage")).font(.title2.weight(.semibold)).fixedSize()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                title
                Spacer()
                if app.cloudUsageEnabled { sourceTabs }
                accountPicker
                periodTabs
            }
            VStack(alignment: .trailing, spacing: 8) {
                HStack(spacing: 8) {
                    title
                    Spacer()
                    if app.cloudUsageEnabled { sourceTabs }
                    accountPicker
                }
                periodTabs
            }
        }
    }

    private var sourceTabs: some View {
        usageTabs {
            ForEach(UsageSourceScope.allCases) { source in
                usageTab(selected: app.selectedUsageSource == source) {
                    app.selectedUsageSource = source
                } label: {
                    Text(source.title)
                }
            }
        }.accessibilityElement(children: .contain)
            .accessibilityLabel(String(localized: "Usage source"))
    }

    @ViewBuilder private var accountPicker: some View {
        if let accountOptions, accountOptions.includeCloud == app.cloudUsageEnabled {
            AccountScopeControl(account: Binding(get: { app.selectedAccount }, set: { app.selectedAccount = $0 }),
                                accounts: accountOptions.ids, currentAccount: app.currentLimits?.accountID, includesUnknown: true)
                .controlSize(.small)
        }
    }

    private var periodTabs: some View {
        usageTabs {
            ForEach(OverviewPeriod.allCases) { item in
                usageTab(selected: period == item) {
                    if item == .week && period == .week { app.advanceWeekRange() }
                    else { storedPeriod = item.rawValue }
                } label: {
                    HStack(spacing: 3) {
                        Text(item == .week ? app.weekRange.title : item.title)
                        if item == .week && period == .week {
                            Image(systemName: "arrow.triangle.2.circlepath").imageScale(.small)
                        }
                    }
                }.help(item == .week && period == .week ? String(localized: "Switch usage period") : item.title)
            }
        }
    }

    private func usageTabs<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 1, content: content).buttonStyle(.plain).font(.callout).padding(2)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 7)).fixedSize()
    }

    private func usageTab<Label: View>(selected: Bool, action: @escaping @MainActor () -> Void,
                                       @ViewBuilder label: () -> Label) -> some View {
        Button(action: action) {
            label().padding(.horizontal, 7).padding(.vertical, 3)
                .background { if selected { RoundedRectangle(cornerRadius: 5).fill(.selection) } }
                .foregroundStyle(selected ? Color(nsColor: .selectedMenuItemTextColor) : .primary)
                .contentShape(Rectangle())
        }.accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func recentConversations(_ report: OverviewReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(String(localized: "Recent conversations")).font(.headline)
                Spacer()
                Text(report.conversations.contains { $0.skydiveDay != nil }
                     ? String(localized: "Cost / Usage") : String(localized: "Cost / Tokens"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if report.conversations.isEmpty {
                Text(String(localized: "No usage attributed to conversations")).foregroundStyle(.secondary).padding(.vertical)
            }
            let rows = report.conversations.map(UsageDisplayRow.init(conversation:))
            ForEach(expansion.visibleRows(rows, initialCount: 3)) { row in
                let open = { records = UsageDetailSelection(row: row, query: row.focusedQuery(report.query)) }
                let deviceName = row.thread.flatMap { thread in
                    row.isRemainder || thread.device == "local" ? nil : app.devices.remoteName(thread.device)
                }
                if row.depth == 0 && row.id != rows.first?.id { Divider() }
                HStack(spacing: 16) {
                    ConversationLabel(row: row, expansion: $expansion, initialCount: 3, deviceName: deviceName, open: open)
                    Button(action: open) {
                        HStack(spacing: 16) {
                            VStack(alignment: .trailing, spacing: 3) {
                                Text(UsageFormatting.money(row.summary.knownAmountNanoUSD))
                                APIAmountNote(estimate: row.summary.knownAmountNanoUSD, api: row.summary.apiKnownAmountNanoUSD)
                            }.frame(minWidth: 105, alignment: .trailing)
                            UsageQuantity(tokens: row.summary.reportedTokens, seconds: row.summary.skydiveSeconds)
                                .frame(width: 100, alignment: .trailing)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                .opacity(row.isRemainder ? 0 : 1)
                        }.monospacedDigit().contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(row.isRemainder)
                }.padding(.vertical, row.depth == 0 ? 5 : 1)
            }
        }.usageSurface()
    }

    private func tokenPart(_ title: String, _ value: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TokenText(value: value).font(.system(size: 18, weight: .medium)).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    func usageSurface() -> some View {
        modifier(LumaSurface())
    }
}
