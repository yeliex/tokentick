import Charts
import SwiftUI
import TokenTickCore

enum UsageChartColors {
    static let tokens = Color.accentColor
    static let money = Color(red: 0.83, green: 0.59, blue: 0.34)
}

struct OverviewChartsView: View {
    let points: [OverviewTrendPoint]
    let hourly: Bool
    let monthly: Bool
    let weekly: Bool
    let query: UsageQuery
    let timezone: String
    let source: UsageSourceScope
    @State private var selectedDate: Date?
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timezone) ?? .gmt
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }
    private var bucket: Calendar.Component { monthly ? .month : weekly ? .weekOfYear : .day }
    private var selected: OverviewTrendPoint? {
        guard let selectedDate else { return nil }
        return points.first { calendar.dateInterval(of: bucket, for: $0.date)?.contains(selectedDate) == true }
    }
    private var tokenMaximum: Double { max(1, points.map { Double($0.summary.totalTokens) }.max() ?? 0) }
    private var moneyMaximum: Double { max(0.01, points.compactMap { $0.summary.knownAmountNanoUSD.map { Double($0) / 1_000_000_000 } }.max() ?? 0) }
    private var hasMoney: Bool { points.contains { $0.summary.knownAmountNanoUSD != nil } }
    private var bucketCount: Double {
        max(1, Double(calendar.dateComponents([bucket], from: domain.lowerBound, to: domain.upperBound).value(for: bucket) ?? points.count))
    }
    private var tokenMean: Double { points.reduce(0) { $0 + Double($1.summary.totalTokens) } / bucketCount }
    private var moneyMean: Double { points.reduce(0) { $0 + Double($1.summary.knownAmountNanoUSD ?? 0) / 1_000_000_000 } / bucketCount }
    private var meanTitle: String { monthly ? String(localized: "Monthly average") : weekly ? String(localized: "Weekly average") : String(localized: "Daily average") }
    private var axisValues: [Double] { (0...4).map { tokenMaximum * Double($0) / 4 } }
    var body: some View {
        let hasTokens = points.contains { $0.summary.reportedTokens != nil }
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text(String(localized: "Usage trend")).font(.headline)
                Spacer()
                if hasTokens { Label("Tokens", systemImage: "square.fill").foregroundStyle(UsageChartColors.tokens) }
                if source != .cloud || hasMoney { Label(String(localized: "Cost"), systemImage: "line.diagonal").foregroundStyle(UsageChartColors.money) }
            }.font(.caption)
            if points.isEmpty {
                ContentUnavailableView(String(localized: "No usage yet"), systemImage: "chart.bar").frame(height: 240)
            } else {
                HStack {
                    if let selected {
                        let date = UsageFormatting.timestamp(selected.date.timeIntervalSince1970, timezone: calendar.timeZone)
                        let tokens = selected.summary.reportedTokens.map { UsageFormatting.tokens($0) + " Tokens" }
                        let duration = selected.summary.skydiveSeconds.map { "Skydive · " + UsageFormatting.duration($0) }
                        let cost = selected.summary.knownAmountNanoUSD != nil || source != .cloud
                            ? UsageFormatting.money(selected.summary.knownAmountNanoUSD) : nil
                        Text([date, tokens, duration, cost].compactMap { $0 }.joined(separator: " · "))
                        APIAmountNote(estimate: selected.summary.knownAmountNanoUSD, api: selected.summary.apiKnownAmountNanoUSD)
                    } else { Text(hasTokens ? "Tokens / $" : "$").foregroundStyle(.secondary) }
                }.font(.caption).monospacedDigit().frame(height: 18)
                Chart {
                    if hasTokens {
                        RuleMark(y: .value(String(localized: "Average tokens"), tokenMean))
                            .foregroundStyle(UsageChartColors.tokens.opacity(0.65)).lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    }
                    if hasMoney {
                        RuleMark(y: .value(String(localized: "Average cost"), moneyMean / moneyMaximum * tokenMaximum))
                            .foregroundStyle(UsageChartColors.money.opacity(0.65)).lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 4]))
                    }
                    ForEach(points) { point in
                        if let tokens = point.summary.reportedTokens {
                            BarMark(x: .value(String(localized: "Time"), point.date, unit: bucket), y: .value("Tokens", Double(tokens)))
                                .foregroundStyle(UsageChartColors.tokens.opacity(selected?.id == point.id ? 1 : selected == nil ? 0.8 : 0.45)).cornerRadius(3)
                                .accessibilityLabel(point.date.formatted())
                                .accessibilityValue(UsageFormatting.exactTokens(tokens) + " Tokens")
                        }
                        if let amount = point.summary.knownAmountNanoUSD {
                            LineMark(x: .value(String(localized: "Time"), point.date, unit: bucket),
                                y: .value(String(localized: "Cost"), Double(amount) / 1_000_000_000 / moneyMaximum * tokenMaximum),
                                series: .value(String(localized: "Cost segment"), moneySegment(at: point.date)))
                                .foregroundStyle(UsageChartColors.money).lineStyle(StrokeStyle(lineWidth: 2))
                                .accessibilityLabel(point.date.formatted())
                                .accessibilityValue(UsageFormatting.money(amount))
                            if points.count == 1 {
                                PointMark(x: .value(String(localized: "Time"), point.date, unit: bucket),
                                    y: .value(String(localized: "Cost"), Double(amount) / 1_000_000_000 / moneyMaximum * tokenMaximum))
                                    .foregroundStyle(UsageChartColors.money)
                            }
                        }
                    }
                    if let selected {
                        RuleMark(x: .value(String(localized: "Selected time"), selected.date, unit: bucket))
                            .foregroundStyle(.secondary).lineStyle(StrokeStyle(dash: [3]))
                    }
                }
                .chartXScale(domain: domain)
                .chartYScale(domain: 0...(tokenMaximum * 1.08))
                .chartXSelection(value: $selectedDate)
                .chartYAxis {
                    if hasTokens {
                        AxisMarks(position: .leading, values: axisValues) { value in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 4]))
                            AxisValueLabel {
                                if let number = value.as(Double.self) { Text(compact(number)).foregroundStyle(UsageChartColors.tokens) }
                            }
                        }
                    }
                    if hasMoney {
                        AxisMarks(position: .trailing, values: axisValues) { value in
                            AxisValueLabel {
                                if let number = value.as(Double.self) {
                                    Text("$" + compact(number / tokenMaximum * moneyMaximum)).foregroundStyle(UsageChartColors.money)
                                }
                            }
                        }
                    }
                }
                .chartXAxis { AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                    AxisValueLabel(format: hourly ? .dateTime.hour().minute() : monthly ? .dateTime.year().month() : .dateTime.month().day())
                } }
                .chartOverlay { proxy in
                    GeometryReader { geometry in
                        Rectangle().fill(.clear).contentShape(Rectangle()).onContinuousHover { phase in
                            switch phase {
                            case .active(let location):
                                if let plot = proxy.plotFrame {
                                    selectedDate = proxy.value(atX: location.x - geometry[plot].origin.x, as: Date.self)
                                }
                            case .ended: selectedDate = nil
                            }
                        }
                    }
                }.frame(height: 260)
                .accessibilityRepresentation {
                    VStack {
                        ForEach(points) { point in
                            let date = UsageFormatting.timestamp(point.date.timeIntervalSince1970, timezone: calendar.timeZone)
                            let tokens = point.summary.reportedTokens.map { UsageFormatting.exactTokens($0) + " Tokens" }
                            let duration = point.summary.skydiveSeconds.map { "Skydive " + UsageFormatting.duration($0) }
                            Text([date, tokens, duration, UsageFormatting.money(point.summary.knownAmountNanoUSD)]
                                .compactMap { $0 }.joined(separator: ", "))
                        }
                    }.accessibilityElement(children: .contain)
                }
                HStack(spacing: 16) {
                    if hasTokens { Text("\(meanTitle) \(compact(tokenMean)) Tokens").foregroundStyle(UsageChartColors.tokens) }
                    if hasMoney { Text("\(meanTitle) $\(compact(moneyMean))").foregroundStyle(UsageChartColors.money) }
                    Spacer()
                }.font(.caption).help(String(localized: "Calculated per day, week, or month in the selected range, including periods without usage. Cost includes only known amounts."))
            }
        }.usageSurface().environment(\.timeZone, calendar.timeZone).environment(\.calendar, calendar)
    }
    // Break the line at missing amounts rather than interpolating across unknown values.
    private func moneySegment(at date: Date) -> Int {
        points.prefix { $0.date < date }.filter { $0.summary.knownAmountNanoUSD == nil }.count
    }
    private func compact(_ number: Double) -> String {
        number.formatted(.number.notation(.compactName).precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US")))
    }
    private var domain: ClosedRange<Date> {
        if let from = query.filters.occurredFrom, let before = query.filters.occurredBefore {
            let start = calendar.dateInterval(of: bucket, for: Date(timeIntervalSince1970: from))?.start ?? Date(timeIntervalSince1970: from)
            let end = calendar.dateInterval(of: bucket, for: Date(timeIntervalSince1970: before - 0.001))?.end ?? Date(timeIntervalSince1970: before)
            return start...end
        }
        let first = points.first?.date ?? .now
        let last = points.last?.date ?? first
        if monthly, let start = calendar.dateInterval(of: .month, for: first)?.start,
           let end = calendar.dateInterval(of: .month, for: last)?.end { return start...end }
        let padding: TimeInterval = hourly ? 1800 : 43200
        return first.addingTimeInterval(-padding)...last.addingTimeInterval(padding)
    }
}

struct ModelUsageView: View {
    let models: [UsageSummary]
    let totalTokens: Int64
    let modes: [OverviewUsageShare]
    let apiModes: [OverviewUsageShare]
    let efforts: [OverviewUsageShare]
    let source: UsageSourceScope
    private enum Metric { case tokens, cost, api }
    @State private var metric = Metric.tokens
    @State private var hovered: SliceID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private struct SliceID: Equatable { let ring: Int; let name: String }
    private let radii: [CGFloat] = [101, 73, 45]
    private var modelShares: [OverviewUsageShare] {
        (models.filter { $0.group != nil } + models.filter { $0.group == nil })
            .map { OverviewUsageShare(name: $0.group ?? "unknown", tokens: $0.reportedTokens ?? 0, amount: $0.knownAmountNanoUSD, apiAmount: $0.apiKnownAmountNanoUSD) }
    }
    private var modeShares: [OverviewUsageShare] {
        let groups = metric == .api ? apiModes : modes
        return groups.filter { $0.name != "unknown" } + groups.filter { $0.name == "unknown" }
    }
    private var effortShares: [OverviewUsageShare] { efforts.filter { $0.name != "unknown" } + efforts.filter { $0.name == "unknown" } }
    private let colors: [Color] = [
        Color(red: 0.43, green: 0.60, blue: 0.66), Color(red: 0.55, green: 0.53, blue: 0.74),
        Color(red: 0.80, green: 0.65, blue: 0.42), Color(red: 0.58, green: 0.70, blue: 0.57),
        Color(red: 0.75, green: 0.49, blue: 0.52), Color(red: 0.43, green: 0.53, blue: 0.73),
        Color(red: 0.72, green: 0.57, blue: 0.72), Color(red: 0.58, green: 0.65, blue: 0.69)
    ]
    private var hasAPIComparison: Bool {
        (modelShares + modes + efforts).contains { UsageFormatting.differingAPIAmount($0.amount, $0.apiAmount) != nil }
    }
    private func amount(_ item: OverviewUsageShare) -> Int64? { metric == .api ? item.apiAmount : item.amount }
    private func value(_ item: OverviewUsageShare) -> Double { Double(metric == .tokens ? item.tokens : amount(item) ?? 0) }
    private func shareTotal(_ items: [OverviewUsageShare], ring: Int) -> Double {
        // Unattributed tokens are part of the overview total and leave a gap in the model ring.
        if ring == 0, metric == .tokens { return Double(totalTokens) }
        return items.reduce(0) { $0 + value($1) }
    }
    private func color(_ item: OverviewUsageShare, index: Int, ring: Int) -> Color {
        item.name == "unknown" ? .secondary.opacity(0.45) : colors[(index + ring * 2) % colors.count]
    }
    private func shareTitle(_ name: String, ring: Int) -> String {
        if name == "unknown" { return String(localized: "Unknown") }
        if ring == 2 { return effortTitle(name) }
        guard ring == 1 else { return name }
        return switch name {
        case "fast": String(localized: "Fast")
        case "standard": String(localized: "Standard")
        case "fast_long_context": String(localized: "Fast + long context")
        case "ultrafast": String(localized: "Ultrafast")
        case "ultrafast_long_context": String(localized: "Ultrafast + long context")
        case "flex": String(localized: "Flex")
        case "flex_long_context": String(localized: "Flex + long context")
        case "long_context": String(localized: "Long context")
        default: name
        }
    }
    private func effortTitle(_ name: String) -> String {
        switch name {
        case "context_compaction": String(localized: "Context compaction")
        case "none": String(localized: "None")
        case "minimal": String(localized: "Minimal")
        case "low": String(localized: "Low")
        case "medium": String(localized: "Medium")
        case "high": String(localized: "High")
        case "xhigh": String(localized: "Extra high")
        case "max": String(localized: "Maximum")
        case "ultra": String(localized: "Ultra")
        default: name
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text(String(localized: "Model usage")).font(.headline)
                Spacer()
                Picker(String(localized: "Metric"), selection: $metric) {
                    Text("Tokens").tag(Metric.tokens)
                    Text(String(localized: "Cost")).tag(Metric.cost)
                    if hasAPIComparison { Text(String(localized: "API pricing")).tag(Metric.api) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: hasAPIComparison ? 235 : 150)
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 24) {
                    rings
                    shareColumns.frame(minWidth: source == .cloud ? 0 : 530)
                }
                VStack(spacing: 20) {
                    rings
                    shareColumns
                }
            }
        }.usageSurface()
            .onChange(of: metric) { hovered = nil }
            .onChange(of: hasAPIComparison) { if !hasAPIComparison && metric == .api { metric = .cost } }
    }
    private var shareColumns: some View {
        HStack(alignment: .top, spacing: 16) {
            shareList(modelShares, title: String(localized: "Model"), ring: 0)
            if source != .cloud {
                let modeTitle = source == .combined ? String(localized: "Usage mode (local)") : String(localized: "Usage mode")
                let effortTitle = source == .combined ? String(localized: "Reasoning effort (local)") : String(localized: "Reasoning effort")
                shareList(modeShares, title: modeTitle, ring: 1)
                shareList(effortShares, title: effortTitle, ring: 2)
            }
        }
    }
    private var rings: some View {
        ZStack {
            ring(modelShares, index: 0)
            if source != .cloud {
                ring(modeShares, index: 1)
                ring(effortShares, index: 2)
            }
        }.frame(width: 220, height: 220)
            .overlay {
                Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        let dx = point.x - 110, dy = point.y - 110
                        let distance = hypot(dx, dy)
                        let visibleRings = source == .cloud ? 0..<1 : radii.indices
                        guard let index = visibleRings.first(where: { abs(distance - radii[$0]) <= 12 }) else {
                            hovered = nil; return
                        }
                        let angle = (atan2(dy, dx) + .pi / 2 + 2 * .pi).truncatingRemainder(dividingBy: 2 * .pi) / (2 * .pi)
                        let items = [modelShares, modeShares, effortShares][index]
                        let total = shareTotal(items, ring: index)
                        hovered = nil
                        guard total > 0 else { return }
                        var end = 0.0
                        for item in items where value(item) > 0 {
                            end += value(item) / total
                            if angle < end { hovered = SliceID(ring: index, name: item.name); break }
                        }
                    case .ended: hovered = nil
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hovered)
    }
    private func ring(_ items: [OverviewUsageShare], index: Int) -> some View {
        let total = shareTotal(items, ring: index)
        let activeCount = items.filter { value($0) > 0 }.count
        return ZStack {
            if activeCount == 0 { Circle().stroke(.quaternary, lineWidth: 18) }
            ForEach(Array(items.enumerated()), id: \.element.id) { offset, item in
                if total > 0, value(item) > 0 {
                    let start = items.prefix(offset).reduce(0) { $0 + value($1) } / total
                    let end = start + value(item) / total
                    let gap = activeCount == 1 ? 0 : min(0.002, (end - start) / 4)
                    let selected = hovered == SliceID(ring: index, name: item.name)
                    Circle().trim(from: start + gap, to: end - gap)
                        .stroke(color(item, index: offset, ring: index), style: StrokeStyle(lineWidth: selected ? 24 : 18, lineCap: .butt))
                        .rotationEffect(.degrees(-90))
                        .scaleEffect(selected ? 1.025 : 1)
                        .opacity(hovered == nil || selected ? 1 : 0.45)
                        .accessibilityLabel(shareTitle(item.name, ring: index))
                        .accessibilityValue(metric == .tokens ? UsageFormatting.exactTokens(item.tokens) : UsageFormatting.money(amount(item)))
                }
            }
        }.frame(width: radii[index] * 2, height: radii[index] * 2)
    }
    private func shareList(_ items: [OverviewUsageShare], title: String, ring: Int) -> some View {
        let total = shareTotal(items, ring: ring)
        let modelsWithoutTokens = ring == 0 ? Set(models.filter { $0.reportedTokens == nil }.map { $0.group ?? "unknown" }) : []
        let skydive = ring == 0 ? models.first { $0.skydiveSeconds != nil } : nil
        let hidesMissing = source != .local && ring == 0
        let entries = items.enumerated().filter {
            !hidesMissing || metric == .tokens || amount($0.element) != nil || $0.element.name == skydive?.group
        }
        return VStack(alignment: .leading, spacing: 5) {
            Text(title).fontWeight(.medium).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.bottom, 3)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(entries, id: \.element.id) { index, item in
                        let selected = hovered == SliceID(ring: ring, name: item.name)
                        let tokens: Int64? = modelsWithoutTokens.contains(item.name) ? nil : item.tokens
                        let seconds = item.name == skydive?.group ? skydive?.skydiveSeconds : nil
                        let estimate = amount(item)
                        let showsShare = total > 0 && (metric == .tokens ? tokens != nil : estimate != nil)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Circle().fill(color(item, index: index, ring: ring)).frame(width: 6, height: 6)
                                Text(shareTitle(item.name, ring: ring)).lineLimit(1).help(shareTitle(item.name, ring: ring))
                                Spacer(minLength: 2)
                                if showsShare || !hidesMissing {
                                    Text(showsShare ? (value(item) / total).formatted(.percent.precision(.fractionLength(0...1))) : "—")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            HStack(spacing: 5) {
                                if estimate != nil || !hidesMissing || seconds != nil { Text(UsageFormatting.money(estimate)) }
                                if (estimate != nil && tokens != nil) || !hidesMissing || seconds != nil { Text("·") }
                                if let seconds {
                                    Text(UsageFormatting.duration(seconds))
                                } else if tokens != nil || !hidesMissing {
                                    Text(UsageFormatting.tokens(tokens) + " Tokens").help(UsageFormatting.exactTokens(tokens))
                                }
                            }.foregroundStyle(.secondary).lineLimit(1).padding(.leading, 12)
                        }.monospacedDigit().padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(selected ? color(item, index: index, ring: ring).opacity(0.16) : .clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                            .onHover { inside in
                                if inside { hovered = SliceID(ring: ring, name: item.name) }
                                else if selected { hovered = nil }
                            }
                    }
                }
            }.frame(maxHeight: 240)
        }.font(.caption).frame(maxWidth: .infinity, alignment: .topLeading)
    }
}
