import TokenTickTelemetry
import AppKit
import SwiftUI
import TokenTickCore

struct UsageRecordsView: View {
    @Environment(ApplicationModel.self) private var app
    let destination: UsageDetailSelection
    private var query: UsageQuery { destination.query }
    private var timezone: TimeZone { TimeZone(identifier: query.timezone ?? "UTC") ?? .gmt }
    private var range: String {
        if let from = query.filters.occurredFrom, let before = query.filters.occurredBefore {
            return "\(UsageFormatting.timestamp(from, timezone: timezone)) – \(UsageFormatting.timestamp(before, timezone: timezone))"
        }
        if case .value(let day) = query.filters.day { return day }
        if let from = query.fromDate, let through = query.throughDate {
            return from == through ? from : "\(from) – \(through)"
        }
        return String(localized: "Lifetime")
    }
    var onClose: () -> Void
    @State private var records: [UsageRecord] = []
    @State private var skydiveDaySummary: UsageSummary?
    @State private var selectedRecord: UsageRecord?
    @State private var page = 0
    @State private var hasMore = false
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        let title = destination.row.detailTitle
        let summary = skydiveDaySummary ?? destination.row.summary
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline).lineLimit(1).truncationMode(.middle).help(title)
                    HStack(spacing: 12) {
                        if let day = destination.row.skydiveDay { Text(day) }
                        if summary.skydiveSeconds == nil { Text(String(localized: "Request records")) }
                        if let tokens = summary.reportedTokens {
                            Text(String(localized: "Requests: \(summary.records.formatted())"))
                            Text(verbatim: "\(UsageFormatting.tokens(tokens)) Tokens")
                        }
                        if let seconds = summary.skydiveSeconds { Text(UsageFormatting.duration(seconds)) }
                        Text(UsageFormatting.money(summary.knownAmountNanoUSD))
                        APIAmountNote(estimate: summary.knownAmountNanoUSD, api: summary.apiKnownAmountNanoUSD)
                    }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                Button(String(localized: "Close"), action: onClose).keyboardShortcut(.cancelAction)
            }.padding(16)
            Divider()
            if let error { Text(error).foregroundStyle(.secondary).textSelection(.enabled).padding(12) }
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    Table(records) {
                        TableColumn(String(localized: "Time")) { row in
                            Text(row.occurredAt.map { UsageFormatting.timestamp($0, timezone: timezone) }
                                 ?? row.usageDate ?? String(localized: "Unknown"))
                        }.width(162)
                        TableColumn(String(localized: "Model")) { row in
                            let model = row.model ?? String(localized: "Other")
                            VStack(alignment: .leading, spacing: 1) {
                                Text(model).lineLimit(1).help(model)
                                if destination.row.isBranch {
                                    let source = row.parentThreadID == nil ? String(localized: "Main conversation")
                                        : row.agentNickname ?? row.threadID ?? String(localized: "Subagent")
                                    Text(source).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(source)
                                }
                                if row.isContextCompaction {
                                    Text("Context compaction").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }.width(min: 125, ideal: 145, max: 155)
                        TableColumn(summary.skydiveSeconds == nil ? "Tokens" : String(localized: "Usage")) { row in
                            UsageQuantity(tokens: row.skydiveSeconds == nil ? row.totalTokens : nil, seconds: row.skydiveSeconds)
                        }.width(summary.skydiveSeconds == nil ? 72 : 86)
                        TableColumn(String(localized: "Subscription estimate")) { row in Text(UsageFormatting.money(row.knownAmountNanoUSD)).monospacedDigit() }
                            .width(119)
                        if records.contains(where: { $0.differingAPIAmount != nil }) {
                            TableColumn(String(localized: "API value")) { row in
                                if let api = row.differingAPIAmount { Text(UsageFormatting.money(api)).monospacedDigit() }
                            }.width(92)
                        }
                        TableColumn(String(localized: "Details")) { row in
                            Button(String(localized: "Details")) { selectedRecord = row }.buttonStyle(.borderless)
                        }.width(65)
                    }
                    .tableStyle(.inset(alternatesRowBackgrounds: false)).scrollContentBackground(.hidden)
                    .overlay {
                        if loading {
                            ProgressView(String(localized: "Loading records"))
                        } else if records.isEmpty && error == nil {
                            ContentUnavailableView(String(localized: "No records yet"), systemImage: "doc.text.magnifyingglass")
                        }
                    }
                    Divider()
                    HStack {
                        Text(String(localized: "Page \(page + 1)")).foregroundStyle(.secondary)
                        Text(range).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(range)
                        Spacer()
                        Button(String(localized: "Previous")) { page -= 1 }.disabled(page == 0 || loading)
                        Button(String(localized: "Next")) { page += 1 }.disabled(!hasMore || loading)
                    }.padding(12)
                }.frame(minWidth: 390, maxHeight: .infinity)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minHeight: 500)
        .sheet(item: $selectedRecord) { record in
            VStack(spacing: 0) {
                HStack {
                    Text(record.skydiveSeconds == nil ? String(localized: "Request details") : "Skydive").font(.headline)
                    Spacer()
                    Button(String(localized: "Close")) { selectedRecord = nil }.keyboardShortcut(.cancelAction)
                }.padding(20)
                Divider()
                if let seconds = record.skydiveSeconds {
                    SkydiveRecordDetail(record: record, seconds: seconds, timezone: timezone)
                } else {
                    UsageRecordDetail(record: record, timezone: timezone)
                }
            }.frame(width: 600, height: 580)
        }
        .task(id: page) {
            guard let store = app.store else { return }
            loading = records.isEmpty; error = nil
            var request = query
            request.limit = 100; request.offset = page * 100
            let current = request
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    return try store.usageRecords(current)
                }
                let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                guard !Task.isCancelled else { return }
                if records != result.rows { records = result.rows }; hasMore = result.hasMore
                skydiveDaySummary = result.skydiveDaySummary
            } catch {
                guard !Task.isCancelled else { return }
                AppTelemetry.capture(error, operation: "records.query")
                self.error = error.localizedDescription; records = []; hasMore = false
            }
            loading = false
        }
        .onChange(of: page) { loading = true; records = [] }
    }
}

private struct SkydiveRecordDetail: View {
    @Environment(ApplicationModel.self) private var app
    let record: UsageRecord
    let seconds: Double
    let timezone: TimeZone

    var body: some View {
        Form {
            Section(String(localized: "Usage")) {
                UsageDetailField(String(localized: "Usage time"), value: UsageFormatting.timestamp(record.occurredAt, timezone: timezone))
                UsageDetailField(String(localized: "Device"), value: app.devices.name(record.device))
                UsageDetailField(String(localized: "Account"), value: record.accountID ?? String(localized: "Unknown"))
                UsageDetailField(String(localized: "Active time"), value: Duration.seconds(seconds)
                    .formatted(.units(allowed: [.seconds], fractionalPart: .init(lengthLimits: 0...3))))
                UsageDetailField(String(localized: "Source"), value: record.skydiveEstimated
                    ? String(localized: "Estimated from activity events") : String(localized: "Local activity statistics"))
            }
            Section(String(localized: "Estimated cost")) {
                let speed = switch record.pricingTier {
                case "default": String(localized: "Default")
                case "fastest": String(localized: "Fastest")
                default: String(localized: "Unknown")
                }
                UsageDetailField(String(localized: "Model speed"), value: speed)
                UsageDetailField(String(localized: "Price per minute"), value: record.skydivePricePerMinute.map { "$\($0)" } ?? "—")
                UsageDetailField(String(localized: "Total"), value: UsageFormatting.exactMoney(record.knownAmountNanoUSD))
            }
            if !record.skydiveTasks.isEmpty {
                Section(String(localized: "Related tasks")) {
                    ForEach(record.skydiveTasks) { task in
                        VStack(alignment: .leading, spacing: 4) {
                            UsageDetailField(String(localized: "Task ID"), value: task.id)
                            UsageDetailField(String(localized: "Created"), value: UsageFormatting.timestamp(task.created, timezone: timezone))
                            UsageDetailField(String(localized: "Last active"), value: UsageFormatting.timestamp(task.lastActivity, timezone: timezone))
                        }
                    }
                }
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden).textSelection(.enabled)
    }
}

private struct UsageRecordDetail: View {
    @Environment(ApplicationModel.self) private var app
    let record: UsageRecord
    let timezone: TimeZone
    private var localLogURL: URL? {
        guard let path = record.lastKnownPath else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        if record.device == "local" { return url }
        guard let device = app.devices.configuration.devices.first(where: { $0.id == record.device }),
              case .directory(let root, _) = device.connection else { return nil }
        let directory = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL.path
        return url.path.hasPrefix(directory == "/" ? directory : directory + "/") ? url : nil
    }
    var body: some View {
        Form {
            Section(String(localized: "Turn attribution")) {
                UsageDetailField(String(localized: "Task"), value: UsageFormatting.taskTitle(record.title, id: record.threadID,
                    parentTitle: record.parentTitle, parentID: record.parentThreadID, nickname: record.agentNickname))
                UsageDetailField(String(localized: "Task ID"), value: record.threadID ?? String(localized: "Unknown"))
                UsageDetailField(String(localized: "Project"), value: UsageFormatting.project(record.projectName))
                UsageDetailField(String(localized: "Account"), value: record.accountID ?? String(localized: "Unknown"))
                UsageDetailField(String(localized: "Turn ID"), value: record.turnID ?? String(localized: "Unknown"))
                UsageDetailField(String(localized: "Usage time"), value: UsageFormatting.timestamp(record.occurredAt, timezone: timezone))
                UsageDetailField(String(localized: "Response ID"), value: record.responseID ?? String(localized: "Unknown"))
                UsageDetailField(String(localized: "Hour / minute"), value: record.hour.flatMap { h in record.minute.map { String(format: "%02d:%02d", h, $0) } } ?? String(localized: "Unknown"))
                UsageDetailField(String(localized: "Statistics date"), value: record.statisticalDate ?? String(localized: "Unknown"))
                UsageDetailField(String(localized: "Pricing date"), value: record.usageDate ?? String(localized: "Unknown"))
            }
            Section(String(localized: "Model and pricing mode")) {
                UsageDetailField(String(localized: "Model"), value: record.model ?? String(localized: "Other"))
                let mode = switch record.pricingTier ?? record.tier {
                case "standard": String(localized: "Standard")
                case "fast": String(localized: "Fast")
                case "ultrafast": String(localized: "Ultrafast")
                case "flex": String(localized: "Flex")
                case let tier?: tier
                case nil: String(localized: "Unknown")
                }
                UsageDetailField(String(localized: "Usage mode"), value: mode)
                if record.isContextCompaction {
                    Text("Context compaction").foregroundStyle(.secondary)
                }
            }
            Section("Tokens") {
                UsageDetailField(String(localized: "Total"), value: UsageFormatting.tokens(record.totalTokens)).help(UsageFormatting.exactTokens(record.totalTokens))
                UsageDetailField(String(localized: "Input"), value: UsageFormatting.tokens(record.inputTokens)).help(UsageFormatting.exactTokens(record.inputTokens))
                UsageDetailField(String(localized: "Cache read"), value: UsageFormatting.tokens(record.cacheReadTokens)).help(UsageFormatting.exactTokens(record.cacheReadTokens))
                UsageDetailField(String(localized: "Cache write"), value: UsageFormatting.tokens(record.cacheWriteTokens)).help(UsageFormatting.exactTokens(record.cacheWriteTokens))
                UsageDetailField(String(localized: "Output"), value: UsageFormatting.tokens(record.outputTokens)).help(UsageFormatting.exactTokens(record.outputTokens))
                UsageDetailField(String(localized: "Reasoning"), value: UsageFormatting.tokens(record.reasoningTokens)).help(UsageFormatting.exactTokens(record.reasoningTokens))
            }
            Section(String(localized: "Estimated rates · $ / million tokens")) {
                if record.isLongContext == true {
                    UsageDetailField(String(localized: "Long-context pricing"), value: String(localized: "Yes"))
                }
                UsageDetailField(String(localized: "Input"), value: record.inputPrice ?? String(localized: "Unknown"))
                UsageDetailField(String(localized: "Cache read"), value: record.cacheReadPrice ?? String(localized: "Unknown"))
                UsageDetailField(String(localized: "Cache write"), value: record.cacheWritePrice ?? String(localized: "Unknown"))
                UsageDetailField(String(localized: "Output"), value: record.outputPrice ?? String(localized: "Unknown"))
            }
            Section(String(localized: "Estimated cost breakdown")) {
                UsageDetailField(String(localized: "Subscription estimate"), value: UsageFormatting.exactMoney(record.knownAmountNanoUSD))
                if let api = record.differingAPIAmount {
                    UsageDetailField(String(localized: "API value"), value: UsageFormatting.exactMoney(api))
                }
                UsageDetailField(String(localized: "Input"), value: UsageFormatting.exactMoney(record.inputAmountNanoUSD))
                UsageDetailField(String(localized: "Cache read"), value: UsageFormatting.exactMoney(record.cacheReadAmountNanoUSD))
                UsageDetailField(String(localized: "Cache write"), value: UsageFormatting.exactMoney(record.cacheWriteAmountNanoUSD))
                UsageDetailField(String(localized: "Output"), value: UsageFormatting.exactMoney(record.outputAmountNanoUSD))
                if record.amountNanoUSD == nil || record.apiAmountNanoUSD == nil {
                    Text(String(localized: "Some usage is unpriced")).foregroundStyle(.secondary)
                }
            }
            Section(String(localized: "Source information")) {
                UsageDetailField(String(localized: "Device"), value: app.devices.name(record.device))
                UsageDetailField(String(localized: "Source"), value: record.source == "local" ? String(localized: "Codex logs") : "API")
                UsageDetailField("Rollout ID", value: record.rolloutID ?? String(localized: "Unknown"))
                UsageDetailField(String(localized: "File name"), value: record.fileName ?? String(localized: "Unknown"))
                UsageDetailField(String(localized: "Original event index"), value: record.sourceOrdinal.map(String.init) ?? String(localized: "Unknown"))
                UsageDetailField(String(localized: "Decompressed line number"), value: record.sourceLine.map(String.init) ?? String(localized: "Unknown"))
                if let path = record.lastKnownPath {
                    UsageDetailField(String(localized: "Last scan position"), value: path)
                    if let url = localLogURL {
                        Button(String(localized: "Show log in Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }.disabled(!FileManager.default.fileExists(atPath: url.path))
                    }
                }
                UsageDetailField(String(localized: "Reasoning effort"), value: record.reasoningEffort ?? String(localized: "Unknown"))
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden).textSelection(.enabled)
    }
}
