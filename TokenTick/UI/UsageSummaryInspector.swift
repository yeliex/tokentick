import TokenTickTelemetry
import SwiftUI
import TokenTickCore

// Grouped Form merges adjacent text; keep each field's label and value separate for screen readers.
struct UsageDetailField: View {
    let title: String
    let value: String

    init(_ title: String, value: String) {
        self.title = title
        self.value = value
    }

    var body: some View {
        LabeledContent(title, value: value)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(title)
            .accessibilityValue(value)
    }
}

struct UsageSummaryInspector: View {
    let row: UsageDisplayRow
    let query: UsageQuery
    var openRecords: () -> Void
    @Environment(ApplicationModel.self) private var app
    @State private var models: [UsageSummary] = []
    @State private var modelError: String?
    var body: some View {
        Form {
            Section {
                Button(row.summary.skydiveSeconds == nil ? String(localized: "Show request records")
                       : String(localized: "Show usage records"), action: openRecords)
            }
            Section(String(localized: "Attribution")) {
                Text(row.detailTitle).font(.headline).textSelection(.enabled)
                if let day = row.skydiveDay {
                    UsageDetailField(String(localized: "Statistics date"), value: day)
                } else if let thread = row.thread {
                    UsageDetailField(String(localized: "Task ID"), value: thread.id)
                    UsageDetailField(String(localized: "Project"), value: UsageFormatting.project(thread.projectName))
                    UsageDetailField(String(localized: "Last active"), value: UsageFormatting.timestamp(thread.lastActiveAt))
                }
            }
            Section(String(localized: "Model breakdown")) {
                if let modelError { Text(modelError).foregroundStyle(.secondary) }
                ForEach(models, id: \.group) { model in
                    LabeledContent(model.group ?? String(localized: "Other")) {
                        UsageQuantity(tokens: model.reportedTokens, seconds: model.skydiveSeconds)
                    }
                    if let estimated = model.skydiveEstimatedSeconds, estimated > 0 {
                        UsageDetailField(String(localized: "Estimated from activity events"), value: UsageFormatting.duration(estimated))
                    }
                }
            }
            if let tokens = row.summary.reportedTokens {
                Section(String(localized: "Token breakdown")) {
                    UsageDetailField(String(localized: "Total"), value: UsageFormatting.tokens(tokens)).help(UsageFormatting.exactTokens(tokens))
                    UsageDetailField(String(localized: "Input"), value: UsageFormatting.tokens(row.summary.inputTokens)).help(UsageFormatting.exactTokens(row.summary.inputTokens))
                    UsageDetailField(String(localized: "Cache read"), value: UsageFormatting.tokens(row.summary.cachedInputTokens)).help(UsageFormatting.exactTokens(row.summary.cachedInputTokens))
                    UsageDetailField(String(localized: "Cache write"), value: UsageFormatting.tokens(row.summary.cacheWriteInputTokens)).help(UsageFormatting.exactTokens(row.summary.cacheWriteInputTokens))
                    UsageDetailField(String(localized: "Output"), value: UsageFormatting.tokens(row.summary.outputTokens)).help(UsageFormatting.exactTokens(row.summary.outputTokens))
                    UsageDetailField(String(localized: "Reasoning"), value: UsageFormatting.tokens(row.summary.reasoningOutputTokens)).help(UsageFormatting.exactTokens(row.summary.reasoningOutputTokens))
                }
            }
            Section(String(localized: "Known cost")) {
                if row.summary.reportedTokens != nil {
                    UsageDetailField(String(localized: "Input"), value: UsageFormatting.money(row.summary.inputAmountNanoUSD))
                    UsageDetailField(String(localized: "Cache read"), value: UsageFormatting.money(row.summary.cacheReadAmountNanoUSD))
                    UsageDetailField(String(localized: "Cache write"), value: UsageFormatting.money(row.summary.cacheWriteAmountNanoUSD))
                    UsageDetailField(String(localized: "Output"), value: UsageFormatting.money(row.summary.outputAmountNanoUSD))
                    if let sky = models.first(where: { $0.skydiveSeconds != nil }) {
                        UsageDetailField("Skydive", value: UsageFormatting.money(sky.knownAmountNanoUSD))
                    }
                }
                UsageDetailField(String(localized: "Subscription estimate"), value: UsageFormatting.money(row.summary.knownAmountNanoUSD))
                if let api = row.summary.differingAPIAmount {
                    UsageDetailField(String(localized: "API value"), value: UsageFormatting.money(api))
                }
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden).textSelection(.enabled)
            .task(id: query) {
                guard let store = app.store else { return }
                var request = query
                request.grouping = .model; request.offset = 0; request.limit = 10_000; request.sort = .tokens
                let current = request
                do {
                    let worker = Task.detached(priority: .userInitiated) {
                        try Task.checkCancellation()
                        return try store.usageReport(current)
                    }
                    let report = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                    guard !Task.isCancelled else { return }
                    if models != report.rows { models = report.rows }; modelError = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    AppTelemetry.capture(error, operation: "usage.models")
                    models = []; modelError = error.localizedDescription
                }
            }
    }
}
