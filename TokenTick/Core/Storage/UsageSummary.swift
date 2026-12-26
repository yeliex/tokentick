import Foundation
import GRDB

public struct UsageSummary: Codable, Sendable, Equatable {
    public let group: String?
    public let records: Int
    public let totalTokens: Int64
    public let inputTokens: Int64?
    public let outputTokens: Int64?
    public let cachedInputTokens: Int64?
    public let cacheWriteInputTokens: Int64?
    public let reasoningOutputTokens: Int64?
    public let knownAmountNanoUSD: Int64?
    public let apiKnownAmountNanoUSD: Int64?
    public let apiUnpricedRecords: Int
    public let inputAmountNanoUSD: Int64?
    public let outputAmountNanoUSD: Int64?
    public let cacheReadAmountNanoUSD: Int64?
    public let cacheWriteAmountNanoUSD: Int64?
    public let completeAmountNanoUSD: Int64?
    public let unpricedTokens: Int64
    public let unpricedRecords: Int
    public let unattributedTokens: Int64
    public internal(set) var skydiveSeconds: Double? = nil
    public internal(set) var skydiveEstimatedSeconds: Double? = nil
    public var reportedTokens: Int64? {
        totalTokens == 0 && records == 0 ? nil : totalTokens
    }

    private enum CodingKeys: String, CodingKey {
        case group, records, totalTokens, inputTokens, outputTokens, cachedInputTokens
        case cacheWriteInputTokens, reasoningOutputTokens, knownAmountNanoUSD, unpricedTokens
        case inputAmountNanoUSD, outputAmountNanoUSD, cacheReadAmountNanoUSD, cacheWriteAmountNanoUSD
        case completeAmountNanoUSD, unpricedRecords, unattributedTokens
        case apiKnownAmountNanoUSD, apiUnpricedRecords
        case skydiveSeconds, skydiveEstimatedSeconds
    }
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(group, forKey: .group)
        try values.encode(records, forKey: .records)
        try values.encode(totalTokens, forKey: .totalTokens)
        try values.encode(inputTokens, forKey: .inputTokens)
        try values.encode(outputTokens, forKey: .outputTokens)
        try values.encode(cachedInputTokens, forKey: .cachedInputTokens)
        try values.encode(cacheWriteInputTokens, forKey: .cacheWriteInputTokens)
        try values.encode(reasoningOutputTokens, forKey: .reasoningOutputTokens)
        try values.encode(knownAmountNanoUSD, forKey: .knownAmountNanoUSD)
        try values.encode(apiKnownAmountNanoUSD, forKey: .apiKnownAmountNanoUSD)
        try values.encode(apiUnpricedRecords, forKey: .apiUnpricedRecords)
        try values.encode(inputAmountNanoUSD, forKey: .inputAmountNanoUSD)
        try values.encode(outputAmountNanoUSD, forKey: .outputAmountNanoUSD)
        try values.encode(cacheReadAmountNanoUSD, forKey: .cacheReadAmountNanoUSD)
        try values.encode(cacheWriteAmountNanoUSD, forKey: .cacheWriteAmountNanoUSD)
        try values.encode(completeAmountNanoUSD, forKey: .completeAmountNanoUSD)
        try values.encode(unpricedTokens, forKey: .unpricedTokens)
        try values.encode(unpricedRecords, forKey: .unpricedRecords)
        try values.encode(unattributedTokens, forKey: .unattributedTokens)
        try values.encodeIfPresent(skydiveSeconds, forKey: .skydiveSeconds)
        try values.encodeIfPresent(skydiveEstimatedSeconds, forKey: .skydiveEstimatedSeconds)
    }
}

extension UsageSummary {
    /// Combine disjoint branches, preserving SQLite SUM semantics for missing components.
    public static func combining(_ summaries: [Self], group: String? = nil) -> Self {
        func sum(_ field: KeyPath<Self, Int64?>) -> Int64? {
            var total: Int64?
            for summary in summaries {
                guard let value = summary[keyPath: field] else { continue }
                guard let next = CloudUsageDay.add(total, value) else { return nil }
                total = next
            }
            return total
        }
        func seconds(_ field: KeyPath<Self, Double?>) -> Double? {
            let values = summaries.compactMap { $0[keyPath: field] }
            return values.isEmpty ? nil : values.reduce(0, +)
        }
        return Self(group: group, records: summaries.reduce(0) { $0 + $1.records },
            totalTokens: summaries.reduce(0) { $0 + $1.totalTokens },
            inputTokens: sum(\.inputTokens), outputTokens: sum(\.outputTokens),
            cachedInputTokens: sum(\.cachedInputTokens), cacheWriteInputTokens: sum(\.cacheWriteInputTokens),
            reasoningOutputTokens: sum(\.reasoningOutputTokens), knownAmountNanoUSD: sum(\.knownAmountNanoUSD),
            apiKnownAmountNanoUSD: sum(\.apiKnownAmountNanoUSD),
            apiUnpricedRecords: summaries.reduce(0) { $0 + $1.apiUnpricedRecords },
            inputAmountNanoUSD: sum(\.inputAmountNanoUSD), outputAmountNanoUSD: sum(\.outputAmountNanoUSD),
            cacheReadAmountNanoUSD: sum(\.cacheReadAmountNanoUSD), cacheWriteAmountNanoUSD: sum(\.cacheWriteAmountNanoUSD),
            completeAmountNanoUSD: sum(\.completeAmountNanoUSD),
            unpricedTokens: summaries.reduce(0) { $0 + $1.unpricedTokens },
            unpricedRecords: summaries.reduce(0) { $0 + $1.unpricedRecords },
            unattributedTokens: summaries.reduce(0) { $0 + $1.unattributedTokens },
            skydiveSeconds: seconds(\.skydiveSeconds), skydiveEstimatedSeconds: seconds(\.skydiveEstimatedSeconds))
    }

    public static func combinedEstimate(local: Int64?, cloudAmount: Int64?) -> Int64? {
        CloudUsageDay.add(local, cloudAmount)
    }

    static func addingCloud(_ cloud: CloudModelUsage, to local: Self?, group: String?) -> Self {
        let add = CloudUsageDay.add
        return Self(group: group, records: local?.records ?? 0,
            totalTokens: add(local?.totalTokens, cloud.tokens) ?? 0,
            inputTokens: add(local?.inputTokens, cloud.input),
            outputTokens: add(local?.outputTokens, cloud.output),
            cachedInputTokens: add(local?.cachedInputTokens, cloud.cached),
            cacheWriteInputTokens: local?.cacheWriteInputTokens,
            reasoningOutputTokens: local?.reasoningOutputTokens,
            knownAmountNanoUSD: combinedEstimate(local: local?.knownAmountNanoUSD, cloudAmount: cloud.amountNanoUSD),
            apiKnownAmountNanoUSD: combinedEstimate(local: local?.apiKnownAmountNanoUSD, cloudAmount: cloud.amountNanoUSD),
            apiUnpricedRecords: local?.apiUnpricedRecords ?? 0,
            inputAmountNanoUSD: local?.inputAmountNanoUSD,
            outputAmountNanoUSD: local?.outputAmountNanoUSD,
            cacheReadAmountNanoUSD: local?.cacheReadAmountNanoUSD,
            cacheWriteAmountNanoUSD: local?.cacheWriteAmountNanoUSD,
            completeAmountNanoUSD: nil,
            unpricedTokens: local?.unpricedTokens ?? 0,
            unpricedRecords: local?.unpricedRecords ?? 0,
            unattributedTokens: local?.unattributedTokens ?? 0,
            skydiveSeconds: local?.skydiveSeconds, skydiveEstimatedSeconds: local?.skydiveEstimatedSeconds)
    }

    init(row: Row) {
        self.init(group: row["group_value"], records: row["records"], totalTokens: row["total_tokens"],
            inputTokens: row["input_tokens"], outputTokens: row["output_tokens"],
            cachedInputTokens: row["cache_read_tokens"], cacheWriteInputTokens: row["cache_write_tokens"],
            reasoningOutputTokens: row["reasoning_tokens"], knownAmountNanoUSD: row["known_amount"],
            apiKnownAmountNanoUSD: row["api_known_amount"], apiUnpricedRecords: row["api_unpriced_records"],
            inputAmountNanoUSD: row["input_amount"], outputAmountNanoUSD: row["output_amount"],
            cacheReadAmountNanoUSD: row["cache_read_amount"], cacheWriteAmountNanoUSD: row["cache_write_amount"],
            completeAmountNanoUSD: row["complete_amount"], unpricedTokens: row["unpriced_tokens"],
            unpricedRecords: row["unpriced_records"], unattributedTokens: row["unattributed_tokens"],
            skydiveSeconds: row["skydive_seconds"], skydiveEstimatedSeconds: row["skydive_estimated_seconds"])
    }
}
