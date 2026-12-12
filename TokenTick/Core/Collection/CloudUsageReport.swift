import Foundation

public enum UsageSourceScope: String, CaseIterable, Sendable, Identifiable {
    case combined, local, cloud
    public var id: Self { self }
}

public struct CloudUsageDay: Codable, Sendable, Equatable {
    public let accountID: String
    public let date: String
    public let models: [CloudModelUsage]
    // A sync can withdraw estimates for specific clients without writing empty usage rows.
    var clearedClientIDs: Set<String> = []

    private enum CodingKeys: String, CodingKey {
        case accountID, date, models
    }

    // Assign the whole UTC report to the same calendar date at noon in UTC+8.
    public var accountingTime: Date? { try? Self.utcDay.parse(date).addingTimeInterval(4 * 3600) }
    private static let utcDay = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day().dateSeparator(.dash)
}

public struct CloudModelUsage: Codable, Sendable, Equatable {
    public let clientID: String
    public let model: String?
    public let tokens: Int64?
    public let input: Int64?
    public let cached: Int64?
    public let output: Int64?
    public let credits: Decimal?
    public let amountNanoUSD: Int64?
    public let inferredFromLocalClient: Bool
}

struct CloudActivityResponse: Decodable {
    let data: [Day]
    let balance_unit: String?

    func hasRelevantUsage(in dates: ClosedRange<String>) -> Bool {
        data.contains { day in
            dates.contains(day.date) && day.clients.contains { client in
                client.surface != nil && client.hasUsage(balanceUnit: balance_unit)
            }
        }
    }
    struct Day: Decodable {
        let date: String
        let clients: [Client]
    }
    struct Client: Decodable {
        let client_id: String
        let credits: Decimal?
        let uncached_text_input_tokens: Int64?
        let cached_text_input_tokens: Int64?
        let text_output_tokens: Int64?
        let text_total_tokens: Int64?

        var surface: String? {
            switch client_id {
            case "CODEX_WORK_WEB": "work_web"
            case "CODEX_WORK_MOBILE": "work_mobile"
            case "CODEX_WEB": "web"
            case "CODEX_MOBILE": "mobile"
            case "CODEX_DESKTOP_APP": "desktop_app"
            default: nil
            }
        }

        var isDesktop: Bool { client_id == "CODEX_DESKTOP_APP" }

        func reportedCredits(balanceUnit: String?) -> Decimal? {
            guard balanceUnit == "credit", let credits, credits >= 0 else { return nil }
            return credits
        }

        func hasUsage(balanceUnit: String?) -> Bool {
            (reportedCredits(balanceUnit: balanceUnit) ?? 0) > 0 || (!isDesktop && (text_total_tokens ?? 0) > 0)
        }
    }
}

private struct CloudAttributionResponse: Decodable {
    let data: [Day]
    let units: String?
    struct Day: Decodable {
        let date: String
        let attribution: [Attribution]?
    }
    struct Attribution: Decodable {
        let surface: String
        let model: String
        let thread_source: String
        let value: Decimal
    }
}

extension CloudUsageDay {
    public static func decodeReports(accountID: String, activity: Data, attribution: Data) throws -> [Self] {
        let counts = try JSONDecoder().decode(CloudActivityResponse.self, from: activity)
        return try decodeReports(accountID: accountID, activity: counts, attribution: attribution)
    }

    static func decodeReports(accountID: String, activity counts: CloudActivityResponse, attribution: Data?) throws -> [Self] {
        let usage = try attribution.map { try JSONDecoder().decode(CloudAttributionResponse.self, from: $0) }
        let dailyUsage = Dictionary((usage?.data ?? []).map { ($0.date, $0) }, uniquingKeysWith: { _, latest in latest })
        return counts.data.compactMap { day in
            guard let date = try? utcDay.parse(day.date), date.formatted(utcDay) == day.date else { return nil }
            let usageDay = dailyUsage[day.date]
            let attribution = (usageDay?.attribution ?? []).filter { $0.value > 0 }
            var result: [CloudModelUsage] = []
            var clearedClientIDs: Set<String> = []
            for client in day.clients {
                guard let surface = client.surface else { continue }
                let isDesktop = client.isDesktop
                let credits = client.reportedCredits(balanceUnit: counts.balance_unit)
                let tokens = isDesktop ? nil : client.text_total_tokens
                guard client.hasUsage(balanceUnit: counts.balance_unit) else {
                    if credits == 0 || tokens == 0 { clearedClientIDs.insert(client.client_id) }
                    continue
                }
                let clientRows = attribution.filter { $0.surface == surface }
                let relevant = isDesktop ? clientRows.filter { $0.thread_source == "cloud_threads.create" } : clientRows
                if isDesktop && (relevant.isEmpty || usage?.units != "percent") {
                    // Stored desktop credits are apportioned. The current total cannot validate an earlier split.
                    clearedClientIDs.insert(client.client_id)
                    continue
                }
                let input = client.uncached_text_input_tokens.flatMap { ordinary in
                    client.cached_text_input_tokens.flatMap { CloudUsageDay.add(ordinary, $0) }
                }
                let totalWeight = clientRows.reduce(Decimal.zero) { $0 + $1.value }
                let byModel = Dictionary(grouping: relevant, by: \.model)
                func estimate(_ model: String?, _ credit: Decimal?) -> Int64? {
                    guard let model, let credit,
                          ["gpt-6.2-sol", "gpt-6.2-astra"].contains(model), day.date >= "2026-11-25"
                    else { return nil }
                    // Reported credits already reflect consumption. Account-wide speed does not identify a client's tier.
                    var raw = credit * 40_000_000
                    var rounded = Decimal.zero
                    NSDecimalRound(&rounded, &raw, 0, .plain)
                    return (0...Decimal(Int64.max)).contains(rounded) ? NSDecimalNumber(decimal: rounded).int64Value : nil
                }
                if !isDesktop && byModel.count <= 1 {
                    let model = byModel.keys.first
                    result.append(CloudModelUsage(clientID: client.client_id, model: model, tokens: tokens, input: input,
                        cached: client.cached_text_input_tokens, output: client.text_output_tokens,
                        credits: credits, amountNanoUSD: estimate(model, credits), inferredFromLocalClient: false))
                } else if totalWeight > 0 {
                    for model in byModel.keys.sorted() {
                        let weight = byModel[model, default: []].reduce(Decimal.zero) { $0 + $1.value }
                        let portion = credits.map { $0 * weight / totalWeight }
                        result.append(CloudModelUsage(clientID: client.client_id, model: model, tokens: nil, input: nil, cached: nil, output: nil,
                            credits: portion, amountNanoUSD: estimate(model, portion), inferredFromLocalClient: isDesktop))
                    }
                    if !isDesktop {
                        result.append(CloudModelUsage(clientID: client.client_id, model: nil, tokens: tokens, input: input,
                            cached: client.cached_text_input_tokens, output: client.text_output_tokens,
                            credits: nil, amountNanoUSD: nil, inferredFromLocalClient: false))
                    }
                }
            }
            guard !result.isEmpty || !clearedClientIDs.isEmpty else { return nil }
            return Self(accountID: accountID, date: day.date,
                        models: result.sorted { $0.clientID < $1.clientID }, clearedClientIDs: clearedClientIDs)
        }
    }

    func retainingKnownAmounts(from previous: Self) -> Self {
        let latest = Dictionary(grouping: models, by: \.clientID)
        let prior = Dictionary(grouping: previous.models, by: \.clientID)
        let clients = Set(latest.keys).union(prior.keys).sorted()
        let merged = clients.flatMap { client -> [CloudModelUsage] in
            let oldRows = prior[client, default: []]
            guard let newRows = latest[client] else { return clearedClientIDs.contains(client) ? [] : oldRows }
            // Keep earlier attribution only when the same activity is reported without its model.
            if newRows.count == 1, oldRows.count == 1,
               let new = newRows.first, let old = oldRows.first, new.model == nil, old.model != nil,
               new.tokens == old.tokens, new.input == old.input, new.cached == old.cached,
               new.output == old.output, new.credits == old.credits {
                return oldRows
            }
            return newRows
        }
        return Self(accountID: accountID, date: date, models: merged)
    }

    public static func add(_ first: Int64?, _ second: Int64?) -> Int64? {
        guard let first else { return second }
        guard let second else { return first }
        let (value, overflow) = first.addingReportingOverflow(second)
        return overflow ? nil : value
    }
}
