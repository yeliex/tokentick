import Foundation
import GRDB

/// nil selects unknown attribution for the dimension; it does not mean unfiltered.
public enum UsageRecordScope: Sendable, Equatable {
    case all, thread(String?), project(String?), model(String?), day(String?)
}

public struct SkydiveTask: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let created: Double
    public let lastActivity: Double
}

public struct UsageRecord: Encodable, Sendable, Identifiable, Equatable {
    public let id: Int64
    public let device: String
    public let accountID: String?
    public let billingMode: String
    public let threadID: String?
    public let title: String?
    public let projectName: String?
    public let turnID: String?
    public let responseID: String?
    public let sourceOrdinal: Int64?
    public let hour: Int?
    public let minute: Int?
    public let occurredAt: Double?
    public let usageDate: String?
    public let statisticalDate: String?
    public let model: String?
    public let tier: String?
    public var isFast: Bool? { CodexServiceTier.isFast(tier) }
    public let isLongContext: Bool?
    public let inputTokens: Int64?
    public let outputTokens: Int64?
    public let cacheReadTokens: Int64?
    public let cacheWriteTokens: Int64?
    public let reasoningTokens: Int64?
    public let totalTokens: Int64
    public let inputPrice: String?
    public let outputPrice: String?
    public let cacheReadPrice: String?
    public let cacheWritePrice: String?
    public let inputAmountNanoUSD: Int64?
    public let outputAmountNanoUSD: Int64?
    public let cacheReadAmountNanoUSD: Int64?
    public let cacheWriteAmountNanoUSD: Int64?
    public let amountNanoUSD: Int64?
    public let knownAmountNanoUSD: Int64?
    public let apiKnownAmountNanoUSD: Int64?
    public let apiAmountNanoUSD: Int64?
    public let source: String
    public let rolloutID: String?
    public let sourceLine: Int?
    public let fileName: String?
    public let lastKnownPath: String?
    public let reasoningEffort: String?
    public let parentThreadID: String?
    public let parentTitle: String?
    public let agentNickname: String?
    public let isContextCompaction: Bool
    public let pricingTier: String?
    public let pricingSource: String?
    public let skydiveSeconds: Double?
    public let skydiveEstimated: Bool
    public let skydiveTasks: [SkydiveTask]
    public var skydivePricePerMinute: Int? {
        skydiveSeconds == nil ? nil : SkydivePricing.pricePerMinute(speed: pricingTier)
    }
    public var pricingIsFast: Bool { (pricingTier ?? tier) == "fast" }

    private enum CodingKeys: String, CodingKey {
        case id, device, accountID, billingMode, threadID, title, projectName, turnID, responseID, sourceOrdinal, hour, minute
        case occurredAt, usageDate, statisticalDate, model
        case tier, isLongContext, inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens
        case reasoningTokens, totalTokens, inputPrice, outputPrice, cacheReadPrice, cacheWritePrice
        case inputAmountNanoUSD, outputAmountNanoUSD, cacheReadAmountNanoUSD, cacheWriteAmountNanoUSD, amountNanoUSD, knownAmountNanoUSD
        case source, rolloutID, sourceLine, fileName, lastKnownPath, reasoningEffort, isContextCompaction, pricingTier, pricingSource
        case apiKnownAmountNanoUSD, apiAmountNanoUSD, parentThreadID, parentTitle, agentNickname
        case skydiveSeconds, skydiveEstimated, skydivePricePerMinute, skydiveTasks
    }
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(device, forKey: .device)
        try values.encode(accountID, forKey: .accountID)
        try values.encode(billingMode, forKey: .billingMode)
        try values.encode(threadID, forKey: .threadID)
        try values.encode(title, forKey: .title)
        try values.encodeIfPresent(parentThreadID, forKey: .parentThreadID)
        try values.encodeIfPresent(parentTitle, forKey: .parentTitle)
        try values.encodeIfPresent(agentNickname, forKey: .agentNickname)
        try values.encode(projectName, forKey: .projectName)
        try values.encode(turnID, forKey: .turnID)
        try values.encode(responseID, forKey: .responseID)
        try values.encode(sourceOrdinal, forKey: .sourceOrdinal)
        try values.encode(hour, forKey: .hour)
        try values.encode(minute, forKey: .minute)
        try values.encode(occurredAt, forKey: .occurredAt)
        try values.encode(usageDate, forKey: .usageDate)
        try values.encode(statisticalDate, forKey: .statisticalDate)
        try values.encode(model, forKey: .model)
        try values.encode(tier, forKey: .tier)
        try values.encode(isLongContext, forKey: .isLongContext)
        try values.encode(inputTokens, forKey: .inputTokens)
        try values.encode(outputTokens, forKey: .outputTokens)
        try values.encode(cacheReadTokens, forKey: .cacheReadTokens)
        try values.encode(cacheWriteTokens, forKey: .cacheWriteTokens)
        try values.encode(reasoningTokens, forKey: .reasoningTokens)
        try values.encode(totalTokens, forKey: .totalTokens)
        try values.encode(inputPrice, forKey: .inputPrice)
        try values.encode(outputPrice, forKey: .outputPrice)
        try values.encode(cacheReadPrice, forKey: .cacheReadPrice)
        try values.encode(cacheWritePrice, forKey: .cacheWritePrice)
        try values.encode(inputAmountNanoUSD, forKey: .inputAmountNanoUSD)
        try values.encode(outputAmountNanoUSD, forKey: .outputAmountNanoUSD)
        try values.encode(cacheReadAmountNanoUSD, forKey: .cacheReadAmountNanoUSD)
        try values.encode(cacheWriteAmountNanoUSD, forKey: .cacheWriteAmountNanoUSD)
        try values.encode(amountNanoUSD, forKey: .amountNanoUSD)
        try values.encode(knownAmountNanoUSD, forKey: .knownAmountNanoUSD)
        try values.encode(apiKnownAmountNanoUSD, forKey: .apiKnownAmountNanoUSD)
        try values.encode(apiAmountNanoUSD, forKey: .apiAmountNanoUSD)
        try values.encode(source, forKey: .source)
        try values.encode(rolloutID, forKey: .rolloutID)
        try values.encode(sourceLine, forKey: .sourceLine)
        try values.encode(fileName, forKey: .fileName)
        try values.encode(lastKnownPath, forKey: .lastKnownPath)
        try values.encode(reasoningEffort, forKey: .reasoningEffort)
        try values.encode(pricingTier, forKey: .pricingTier)
        try values.encode(isContextCompaction, forKey: .isContextCompaction)
        try values.encode(pricingSource, forKey: .pricingSource)
        if let skydiveSeconds {
            try values.encode(skydiveSeconds, forKey: .skydiveSeconds)
            try values.encode(skydiveEstimated, forKey: .skydiveEstimated)
            try values.encode(skydivePricePerMinute, forKey: .skydivePricePerMinute)
            try values.encode(skydiveTasks, forKey: .skydiveTasks)
        }
    }
}

public struct UsageRecordPage: Encodable, Sendable {
    public let timezone: String
    public let rows: [UsageRecord]
    public let hasMore: Bool
    public let skydiveDaySummary: UsageSummary?
    public let granularity = "usage_event"
    public let amountUnit = "nanoUSD"
    public let priceUnit = "USD_per_million_tokens"
}

extension UsageRecord {
    init(row: Row) throws {
        let tasks: String? = row["skydive_tasks"]
        self.init(id: row["id"], device: row["device"], accountID: row["account_id"], billingMode: row["billing_mode"], threadID: row["thread_id"],
            title: row["title"], projectName: row["project_name"], turnID: row["turn_id"],
            responseID: row["response_id"], sourceOrdinal: row["source_ordinal"], hour: row["hour"], minute: row["minute"],
            occurredAt: row["occurred_at"],
            usageDate: row["usage_date"], statisticalDate: row["statistical_date"], model: row["model"],
            tier: row["tier"], isLongContext: row["is_long_context"], inputTokens: row["input_tokens"],
            outputTokens: row["output_tokens"], cacheReadTokens: row["cache_read_tokens"],
            cacheWriteTokens: row["cache_write_tokens"], reasoningTokens: row["reasoning_tokens"],
            totalTokens: row["total_tokens"], inputPrice: row["input_price"], outputPrice: row["output_price"],
            cacheReadPrice: row["cache_read_price"], cacheWritePrice: row["cache_write_price"],
            inputAmountNanoUSD: row["input_amount"], outputAmountNanoUSD: row["output_amount"],
            cacheReadAmountNanoUSD: row["cache_read_amount"], cacheWriteAmountNanoUSD: row["cache_write_amount"],
            amountNanoUSD: row["amount"], knownAmountNanoUSD: row["known_amount"],
            apiKnownAmountNanoUSD: row["api_known_amount"], apiAmountNanoUSD: row["api_amount"], source: row["source"],
            rolloutID: row["rollout_id"], sourceLine: row["source_line"], fileName: row["file_name"],
            lastKnownPath: row["current_path"], reasoningEffort: row["reasoning_effort"],
            parentThreadID: row["parent_thread_id"], parentTitle: row["parent_title"], agentNickname: row["agent_nickname"],
            isContextCompaction: row["is_context_compaction"],
            pricingTier: row["pricing_tier"], pricingSource: row["pricing_source"],
            skydiveSeconds: row["skydive_seconds"], skydiveEstimated: row["skydive_estimated"],
            skydiveTasks: try tasks.map { try JSONDecoder().decode([SkydiveTask].self, from: Data($0.utf8)) } ?? [])
    }
}
