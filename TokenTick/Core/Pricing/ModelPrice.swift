import Foundation

struct PriceRates: Codable, Equatable, Sendable {
    var input: Decimal?
    var output: Decimal?
    var cacheRead: Decimal?
    var cacheWrite: Decimal?
    static let unknown = PriceRates()

    enum CodingKeys: String, CodingKey {
        case input, output
        case cacheRead = "cache_read"
        case cacheWrite = "cache_write"
    }

    func validated() throws -> Self {
        for price in [input, output, cacheRead, cacheWrite].compactMap({ $0 }) {
            guard !price.isNaN, price >= 0 else { throw PriceError.invalidRate }
        }
        return self
    }

    func scaled(by factor: Decimal) throws -> Self {
        guard !factor.isNaN, factor >= 0 else { throw PriceError.invalidRate }
        func multiply(_ rate: Decimal?) throws -> Decimal? {
            guard var rate else { return nil }
            var factor = factor
            var result = Decimal()
            guard NSDecimalMultiply(&result, &rate, &factor, .bankers) == .noError else { throw PriceError.amountOverflow }
            return result
        }
        return try Self(input: multiply(input), output: multiply(output),
                        cacheRead: multiply(cacheRead), cacheWrite: multiply(cacheWrite)).validated()
    }
}

struct ModelPrice: Codable, Equatable, Sendable {
    let model: String
    let date: String
    let tier: String
    let rates: PriceRates
    let long: PriceRates
    let longContextThreshold: Int64?
    let contextRule: ContextRule
    let source: PriceSource
    var effectiveAt: Date? = nil

    enum ContextRule: String, Codable { case uniform, requestInputGreaterThan, unsupported }

    /// Prices and rules determine snapshot changes; source descriptions do not.
    func samePricing(as other: Self) -> Bool {
        tier == other.tier && rates == other.rates && long == other.long
            && longContextThreshold == other.longContextThreshold && contextRule == other.contextRule
    }
}

struct PriceSource: Codable, Equatable, Sendable {
    var isBundled: Bool? = nil
    let url: String
    let combinationRule: String?
    let combinationSource: String?
    let contextRule: ModelPrice.ContextRule
}

enum PriceError: Error, LocalizedError {
    case invalidRate, invalidDocument, invalidDate, amountOverflow, invalidUsage
    var errorDescription: String? {
        switch self {
        case .invalidRate: String(localized: "Model prices must be nonnegative decimal numbers.", bundle: .module)
        case .invalidDocument: String(localized: "The price response has no valid OpenAI model entries.", bundle: .module)
        case .invalidDate: String(localized: "Price dates must use a valid UTC YYYY-MM-DD format.", bundle: .module)
        case .amountOverflow: String(localized: "The cost exceeds the integer nanoUSD range. No approximate result was written.", bundle: .module)
        case .invalidUsage: String(localized: "Token totals or cache components are inconsistent. Cost cannot be calculated reliably.", bundle: .module)
        }
    }
}
