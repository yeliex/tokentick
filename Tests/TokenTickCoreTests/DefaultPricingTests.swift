import Foundation
import GRDB
import Testing
@testable import TokenTickCore

struct DefaultPricingTests {
    @Test func bundledAutoReviewIsFreeAcrossServiceTiers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO usage(model, usage_date, tier, billing_mode, input_tokens, output_tokens,
                    cache_read_tokens, cache_write_tokens, total_tokens, source, rollout_id, source_line)
                VALUES ('codex-auto-review', '2026-11-24', NULL, 'plan', 10, 4, 2, 1, 14, 'local', 'review', 1),
                       ('codex-auto-review', '2026-11-24', 'fast', 'plan', 10, 4, 2, 1, 14, 'local', 'review', 2),
                       ('codex-auto-review', '2026-11-24', 'ultrafast', 'plan', 10, 4, NULL, NULL, 14, 'local', 'review', 3)
                """)
        }
        #expect(try store.repriceUsage().fullyPriced == 3)
        let rows = try store.usageRecords().rows
        #expect(rows.count == 3)
        #expect(rows.allSatisfy { $0.totalTokens == 14 && $0.amountNanoUSD == 0 && $0.apiAmountNanoUSD == 0 })
        #expect(Set(rows.compactMap(\.pricingTier)) == ["standard", "fast", "ultrafast"])
    }

    @Test func solSubscriptionContextWaiverUsesRequestTime() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO usage(model,usage_date,occurred_at,tier,billing_mode,input_tokens,output_tokens,
                    cache_read_tokens,cache_write_tokens,total_tokens,source,rollout_id,source_line)
                VALUES
                    ('gpt-6.1-sol','2026-10-11',unixepoch('2026-10-11 23:47:59'),'standard','plan',272001,0,0,0,272001,'local','one',1),
                    ('gpt-6.1-sol','2026-10-11',unixepoch('2026-10-11 23:48:00'),'standard','plan',272001,0,0,0,272001,'local','one',2),
                    ('gpt-6.1-sol','2026-10-11',unixepoch('2026-10-11 23:48:00'),'standard','api',272001,0,0,0,272001,'local','one',3),
                    ('gpt-6.1-sol','2026-10-11',unixepoch('2026-10-11 23:47:59'),'fast','plan',272001,0,0,0,272001,'local','one',4)
                """)
        }
        #expect(try store.repriceUsage().fullyPriced == 4)
        let rows = try store.usageRecords().rows.sorted { $0.id < $1.id }
        #expect(rows.map(\.amountNanoUSD) == [1_088_004_000, 544_002_000, 1_088_004_000, 2_720_010_000])
        #expect(rows.map(\.apiAmountNanoUSD) == [1_088_004_000, 1_088_004_000, 1_088_004_000, 2_176_008_000])

        try store.pool.write { db in
            try db.execute(sql: """
                UPDATE app_metadata SET value='10' WHERE key='pricing_algorithm';
                UPDATE usage SET amount=544002000, input_amount=544002000, input_price='2', is_long_context=0 WHERE source_line=1;
                """)
        }
        let report = try store.repriceUsage(onlyMissing: true)
        #expect(report.examined == 2 && report.changed == 1)
        #expect(try store.usageRecords().rows.sorted { $0.id < $1.id } == rows)
    }

    @Test func subscriptionAndAPIAmountsSurviveRepricingAndAggregation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO usage(model,usage_date,tier,billing_mode,input_tokens,output_tokens,cache_read_tokens,cache_write_tokens,
                    total_tokens,source,rollout_id,source_line)
                VALUES ('gpt-6-astra','2026-11-02','fast','plan',406199,1955,405888,0,408154,'local','one',1)
                """)
        }
        _ = try store.repriceUsage()
        let record = try #require(try store.usageRecords().rows.first)
        #expect(record.amountNanoUSD == 1_266_870_000 && record.apiAmountNanoUSD == 1_929_242_000)
        _ = try store.rebuildStatistics(timezone: "UTC")
        let summary = try #require(try store.usageReport(UsageQuery(timezone: "UTC")).rows.first)
        #expect(summary.knownAmountNanoUSD == record.amountNanoUSD)
        #expect(summary.apiKnownAmountNanoUSD == record.apiAmountNanoUSD && summary.apiUnpricedRecords == 0)
        let overview = try store.overviewReport(period: .all, now: Date(), timezone: "UTC")
        #expect(overview.modes.map(\.name) == ["fast"])
        #expect(overview.apiModes.map(\.name) == ["fast_long_context"])
        #expect(overview.modes.first?.amount == 1_266_870_000)
        #expect(overview.apiModes.first?.apiAmount == 1_929_242_000)
    }

    @Test func subscriptionOverridesSurviveTheAPIPromotionCutover() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        try store.pool.write { db in
            try db.execute(sql: """
                INSERT INTO usage(model,usage_date,occurred_at,tier,billing_mode,input_tokens,output_tokens,
                    cache_read_tokens,cache_write_tokens,total_tokens,source,rollout_id,source_line)
                VALUES
                    ('gpt-6.2-sol','2027-03-01',unixepoch('2027-03-01 07:59:59'),'ultrafast','plan',100,10,50,0,110,'local','one',1),
                    ('gpt-6.2-sol','2027-03-01',unixepoch('2027-03-01 08:00:00'),'ultrafast','plan',100,10,50,0,110,'local','one',2),
                    ('gpt-6.2-sol','2027-03-01',unixepoch('2027-03-01 07:59:59'),'ultrafast','api',100,10,50,0,110,'local','one',3),
                    ('gpt-6.2-sol','2027-03-01',unixepoch('2027-03-01 07:59:59'),'fast','plan',100,10,50,0,110,'local','one',4)
                """)
        }
        #expect(try store.repriceUsage().fullyPriced == 4)
        let rows = try store.usageRecords().rows.sorted { $0.id < $1.id }
        #expect(rows.map(\.amountNanoUSD) == [1_230_000, 1_230_000, 615_000, 410_000])
        #expect(rows.map(\.apiAmountNanoUSD) == [615_000, 1_230_000, 615_000, 410_000])

        try store.pool.write { db in
            // Simulate the previous algorithm and an already displayed API amount.
            try db.execute(sql: """
                UPDATE app_metadata SET value='9' WHERE key='pricing_algorithm';
                UPDATE usage SET amount=615000, input_amount=300000, output_amount=300000, cache_read_amount=15000,
                    api_amount=616000, api_input_amount=301000 WHERE source_line=1;
                """)
        }
        #expect(try store.needsRepricing())
        let report = try store.repriceUsage(onlyMissing: true)
        #expect(report.examined == 2 && report.changed == 1)
        let updated = try #require(try store.usageRecords().rows.first { $0.sourceLine == 1 })
        #expect(updated.amountNanoUSD == 1_230_000 && updated.apiAmountNanoUSD == 616_000)
        #expect(try !store.needsRepricing())
    }

    @Test func retiredCodexModelPricesOfflineAndStoredHistoryWins() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try UsageStore(databaseURL: root.appendingPathComponent("usage.sqlite"))
        let price = try store.pool.read { try UsageStore.modelPrice(db: $0, model: "gpt-5.2-codex", date: "2025-12-01") }
        #expect(price?.rates.input == Decimal(string: "1.75"))
        #expect(price?.rates.cacheRead == Decimal(string: "0.175"))
        #expect(price?.source.isBundled == true)
        let tokens = TokenUsage(inputTokens: 1_000, outputTokens: 100, cachedInputTokens: 500, cacheWriteInputTokens: 0,
                                reasoningOutputTokens: 0, totalTokens: 1_100)
        #expect(try UsagePricing.calculate(tokens: tokens, price: price).amount == 2_362_500)
        let missing = UsagePricingTests.price(model: "gpt-5.2-codex", rates: .unknown)
        _ = try store.savePrices([missing], date: "2026-09-09")
        #expect(try store.pool.read { try UsageStore.modelPrice(db: $0, model: "gpt-5.2-codex", date: "2026-09-09") }?.source.isBundled == true)
        let priceUpdate = UsagePricingTests.price(model: "gpt-5.2-codex", date: "2026-09-10",
                                                 rates: PriceRates(input: 2, output: 16, cacheRead: 0.2))
        _ = try store.savePrices([priceUpdate], date: "2026-09-10")
        let updated = try store.pool.read { try UsageStore.modelPrice(db: $0, model: "gpt-5.2-codex", date: "2026-09-10") }
        #expect(updated?.rates.input == 2 && updated?.source.isBundled != true)
        #expect(try store.pool.read { try UsageStore.modelPrice(db: $0, model: "unpublished-model", date: "2026-09-10") } == nil)
        #expect(try BundledModelPrices.price(model: "gpt-6-astra", tier: "fast")?.long.input == 40)
    }

    @Test func failedMigrationRollsBackWithoutCreatingBackup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("usage.sqlite")
        let old = try DatabaseQueue(path: url.path)
        try old.write { try $0.execute(sql: "CREATE TABLE usage(value TEXT); INSERT INTO usage VALUES ('retain')") }
        #expect(throws: (any Error).self) { try UsageStore(databaseURL: url) }
        try old.read { db throws -> Void in
            #expect(try String.fetchOne(db, sql: "SELECT value FROM usage") == "retain")
            #expect(try !db.tableExists("threads"))
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Backups").path))
    }
}
