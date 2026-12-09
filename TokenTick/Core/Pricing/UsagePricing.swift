import Foundation

struct UsagePricing {
    // The subscription waiver was announced at 2026-10-11 23:48 UTC.
    // https://x.com/thsottiaux/status/2109430894604026039
    static let solLongContextWaiver: TimeInterval = 1_791_762_480

    // Included usage multipliers that differ from API pricing.
    // https://learn.chatgpt.com/docs/pricing?codex-pricing-plans=individual#speed-multipliers
    static let subscriptionMultipliers: [String: [String: Decimal]] = [
        "gpt-6-astra": ["fast": 2.5, "ultrafast": 8],
        "gpt-6-sol": ["fast": 2.5],
        "gpt-6-luna": ["fast": 2.5],
        "gpt-6.1-sol": ["fast": 2.5, "ultrafast": 8],
        "gpt-6.1-terra": ["fast": 2.5],
        "gpt-6.2-astra": ["ultrafast": 6],
        "gpt-6.2-sol": ["ultrafast": 6],
    ]

    struct Result {
        let rates: PriceRates
        let isLongContext: Bool?
        let inputAmount: Int64?
        let outputAmount: Int64?
        let cacheReadAmount: Int64?
        let cacheWriteAmount: Int64?
        let amount: Int64?
    }

    static func calculate(tokens: TokenUsage, price: ModelPrice?, applyLongContextRates: Bool = true,
                          rateMultiplier: Decimal = 1) throws -> Result {
        let reportedTotal = tokens.inputTokens.addingReportingOverflow(tokens.outputTokens)
        guard tokens.inputTokens >= 0, tokens.outputTokens >= 0, !reportedTotal.overflow,
              reportedTotal.partialValue == tokens.totalTokens else { throw PriceError.invalidUsage }
        let cacheRead = tokens.cachedInputTokens ?? (tokens.inputTokens == 0 ? 0 : nil)
        let cacheWrite = tokens.cacheWriteInputTokens ?? (tokens.inputTokens == 0 ? 0 : nil)
        if let cacheRead, cacheRead > tokens.inputTokens { throw PriceError.invalidUsage }
        if let cacheWrite, cacheWrite > tokens.inputTokens { throw PriceError.invalidUsage }
        let ordinaryInput: Int64?
        if let cacheRead, let cacheWrite {
            guard cacheRead <= tokens.inputTokens - cacheWrite else { throw PriceError.invalidUsage }
            ordinaryInput = tokens.inputTokens - cacheRead - cacheWrite
        } else { ordinaryInput = nil }
        let isLong: Bool? = if !applyLongContextRates, price != nil { false } else if let price {
            switch price.contextRule {
            case .uniform: false
            case .requestInputGreaterThan: price.longContextThreshold.map { tokens.inputTokens > $0 }
            case .unsupported: nil
            }
        } else { nil }
        var rates: PriceRates
        if let price, let isLong {
            rates = isLong ? price.long : price.rates
        } else { rates = .unknown }
        if rateMultiplier != 1 {
            rates = try rates.scaled(by: rateMultiplier)
        }
        let input = try amount(tokens: ordinaryInput, rate: rates.input)
        let output = try amount(tokens: tokens.outputTokens, rate: rates.output)
        let read = try amount(tokens: cacheRead, rate: rates.cacheRead)
        let write = try amount(tokens: cacheWrite, rate: rates.cacheWrite)
        return Result(rates: rates, isLongContext: isLong, inputAmount: input, outputAmount: output,
                      cacheReadAmount: read, cacheWriteAmount: write, amount: try total([input, output, read, write]))
    }

    static func total(_ components: [Int64?]) throws -> Int64? {
        let known = components.compactMap { $0 }
        guard known.count == components.count else { return nil }
        var sum: Int64 = 0
        for component in known {
            let next = sum.addingReportingOverflow(component)
            guard !next.overflow else { throw PriceError.amountOverflow }
            sum = next.partialValue
        }
        return sum
    }

    /// USD per million tokens × tokens × 1000 = nanoUSD; use Decimal arithmetic and banker's rounding.
    static func amount(tokens: Int64?, rate: Decimal?) throws -> Int64? {
        guard let tokens else { return rate == 0 ? 0 : nil }
        if tokens == 0 { return 0 }
        guard let rate else { return nil }
        guard tokens > 0, rate >= 0, !rate.isNaN else { throw PriceError.invalidRate }
        var left = Decimal(tokens)
        var right = rate
        var product = Decimal()
        guard NSDecimalMultiply(&product, &left, &right, .bankers) == .noError else { throw PriceError.amountOverflow }
        var scale = Decimal(1_000)
        var nano = Decimal()
        guard NSDecimalMultiply(&nano, &product, &scale, .bankers) == .noError else { throw PriceError.amountOverflow }
        var rounded = Decimal()
        NSDecimalRound(&rounded, &nano, 0, .bankers)
        guard rounded >= 0, rounded <= Decimal(Int64.max) else { throw PriceError.amountOverflow }
        return NSDecimalNumber(decimal: rounded).int64Value
    }
}
