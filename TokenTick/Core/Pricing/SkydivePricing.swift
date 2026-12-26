import Foundation

enum SkydivePricing {
    /// Full USD per active minute. Skydive has no separate API token rate.
    static func pricePerMinute(speed: String?) -> Int? {
        switch speed {
        case "default": 2
        case "fastest": 20
        default: nil
        }
    }

    static func amount(seconds: Double, speed: String?) throws -> Int64? {
        guard let price = pricePerMinute(speed: speed) else { return nil }
        guard seconds.isFinite, seconds > 0 else { throw PriceError.invalidRate }
        var nano = Decimal(seconds) * Decimal(price) * 1_000_000_000 / 60
        var rounded = Decimal()
        NSDecimalRound(&rounded, &nano, 0, .bankers)
        guard !rounded.isNaN, rounded >= 0, rounded <= Decimal(Int64.max) else { throw PriceError.amountOverflow }
        return NSDecimalNumber(decimal: rounded).int64Value
    }
}
