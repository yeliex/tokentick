import TokenTickCore
import Foundation
import SwiftUI

enum UsageFormatting {
    static func taskTitle(_ title: String?, id: String?, parentTitle: String?, parentID: String?, nickname: String?) -> String {
        if let parentID {
            return [parentTitle ?? parentID, String(localized: "Subagent"), nickname]
                .compactMap { $0 }.joined(separator: " · ")
        }
        return title ?? id ?? String(localized: "Unattributed")
    }
    static func project(_ name: String?) -> String { name == "Chat" ? String(localized: "Chat") : name ?? String(localized: "Unattributed") }
    static func tokens(_ value: Int64?) -> String {
        value.map { $0.formatted(.number.notation(.compactName).precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US"))) } ?? "—"
    }
    static func exactTokens(_ value: Int64?) -> String { value.map { $0.formatted() } ?? String(localized: "Unknown") }
    static func duration(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(.units(width: .narrow, maximumUnitCount: 2,
            fractionalPart: seconds < 1 ? .show(length: 2) : .hide))
    }
    static func money(_ value: Int64?) -> String {
        guard let value else { return "—" }
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = "USD"
        formatter.currencySymbol = "$"
        formatter.maximumFractionDigits = 2
        return formatter.string(from: NSDecimalNumber(decimal: Decimal(value) / Decimal(1_000_000_000))) ?? "—"
    }
    static func exactMoney(_ value: Int64?) -> String {
        value.map { "$" + NSDecimalNumber(decimal: Decimal($0) / Decimal(1_000_000_000)).stringValue } ?? String(localized: "Unknown")
    }
    static func differingAPIAmount(_ estimate: Int64?, _ api: Int64?) -> Int64? {
        guard let estimate, let api, estimate != api else { return nil }
        return api
    }
    static func compactMoney(_ value: Int64) -> String {
        let dollars = Decimal(value) / Decimal(1_000_000_000)
        return "$" + dollars.formatted(.number.notation(.compactName).precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US")))
    }
    static func timestamp(_ value: Double?, timezone: TimeZone = .current) -> String {
        value.map { Date(timeIntervalSince1970: $0).formatted(Date.FormatStyle(date: .abbreviated, time: .standard, timeZone: timezone)) } ?? String(localized: "Not recorded yet")
    }
}

struct TokenText: View {
    let value: Int64?
    var body: some View {
        Text(UsageFormatting.tokens(value)).monospacedDigit()
            .help(UsageFormatting.exactTokens(value))
            .accessibilityLabel(UsageFormatting.exactTokens(value))
    }
}

struct UsageQuantity: View {
    let tokens: Int64?
    let seconds: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if tokens != nil || seconds == nil {
                TokenText(value: tokens)
            }
            if let seconds {
                Text(UsageFormatting.duration(seconds))
                    .help(String(localized: "Skydive activity"))
            }
        }.monospacedDigit().lineLimit(1)
    }
}

struct APIAmountNote: View {
    let estimate: Int64?
    let api: Int64?
    var font: Font = .caption
    var showsEqualAmount = false

    var body: some View {
        if let amount = showsEqualAmount ? api : UsageFormatting.differingAPIAmount(estimate, api) {
            Text(String(localized: "\(UsageFormatting.money(amount)) API"))
                .font(font).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

struct PricingEstimateLabel: View {
    let title: String
    @State private var showsNotes = false

    var body: some View {
        let notes = String(localized: """
            Some Fast and Ultrafast modes use higher subscription multipliers than the API, so the same allowance covers less work.

            Subscription usage has no long-context surcharge from October 12, 2026 onward.

            In testing, GPT-6.2 Astra showed no reduction in subscription allowance usage compared with GPT-6 Astra.
            """) + "\n\n" + String(localized: "Both estimates include Skydive at its per-minute list price, calculated by the second.")
        HStack(spacing: 4) {
            Text(title)
            Button { showsNotes.toggle() } label: {
                Image(systemName: "info.circle")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Pricing notes"))
            .help(notes)
            .popover(isPresented: $showsNotes, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(notes)
                    Link("View docs", destination: URL(string: "https://learn.chatgpt.com/docs/pricing#speed-multipliers")!)
                }.font(.callout).foregroundStyle(.primary).frame(width: 320, alignment: .leading).padding(16)
            }
        }.foregroundStyle(.secondary)
    }
}

extension UsageSummary {
    var differingAPIAmount: Int64? { UsageFormatting.differingAPIAmount(knownAmountNanoUSD, apiKnownAmountNanoUSD) }
}

extension UsageRecord {
    var differingAPIAmount: Int64? { UsageFormatting.differingAPIAmount(knownAmountNanoUSD, apiKnownAmountNanoUSD) }
}

extension OverviewPeriod {

    var title: String {
        switch self {
        case .day: String(localized: "Today")
        case .week: String(localized: "7 days")
        case .month: String(localized: "30 days")
        case .quarter: String(localized: "90 days")
        case .year: String(localized: "1 year")
        case .all: String(localized: "Lifetime")
        }
    }
}
