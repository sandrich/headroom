import Foundation
import Testing
@testable import Headroom

struct ClaudeAccountsTests {
    @Test func keychainServiceHashesConfigPath() {
        // Checked against the entry Claude Code 2.1 created for CLAUDE_CONFIG_DIR=/Users/sanc/.claude-work.
        #expect(ClaudeLimitsClient.keychainService("/Users/sanc/.claude-work") == "Claude Code-credentials-6e0b6930")
    }

    @Test func rowsGroupLimitsByNameAcrossAccounts() {
        func e(_ name: String, _ p: Double) -> LimitEntry { LimitEntry(id: name, name: name, percent: p) }
        let a = ClaudeLimits(all: [e("Session (5h)", 2), e("Weekly", 28), e("Weekly Fable", 2)], fetchedAt: Date())
        let b = ClaudeLimits(all: [e("Weekly", 40), e("Weekly Sonnet", 5), e("Session (5h)", 10)], fetchedAt: Date(), account: "Work")
        let rows = limitRows([a, b])
        #expect(rows.map { $0[0].entry.name } == ["Session (5h)", "Weekly", "Weekly Fable", "Weekly Sonnet"])
        #expect(rows[0].map(\.account) == [0, 1])
        #expect(rows[1].map(\.entry.percent) == [28, 40])
        #expect(rows[3].map(\.account) == [1])
    }

    @Test func extraAccountsShowDashboardWithoutDefaultLogin() {
        let store = Store()
        #expect(!store.claudeAvailable && !store.claudeHasAccounts)
        store.claudeExtra = [ClaudeLimits(all: [], fetchedAt: Date(), account: "Work")]
        #expect(!store.claudeAvailable && store.claudeHasAccounts)
    }

    @Test(arguments: [
        ("max", "default_claude_max_20x", "Ultra"),
        ("max", "default_claude_max_5x", "Max"),
        ("max", nil, "Max"),
        ("ultra", "default_claude_ultra", "Ultra"),
        ("ultra", "default_claude_ultra_10x", "Ultra"),
        ("ultra", "default_claude_max_20x", "Ultra"),
        ("ultra", nil, "Ultra"),
        ("pro", "default_claude_ai", "Pro"),
        ("free", nil, "Free"),
        ("team", "default_claude_ai", "Team"),
        (nil, "default_claude_max_20x", "Ultra"),
        (nil, "default_claude_max_5x", "Max"),
        (nil, nil, nil),
        ("", nil, nil),
    ] as [(String?, String?, String?)])
    func mapsSubscriptionAndTierToCurrentPlanName(_ sub: String?, _ tier: String?, _ expected: String?) {
        #expect(ClaudeLimitsClient.planName(sub, tier) == expected)
    }

    private func json(_ s: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any])
    }

    @Test func parsesVerifiedUltraWithoutSessionLimit() throws {
        let limits = ClaudeLimitsClient.parse(try json("""
            {
              "limits": [
                {"kind": "weekly_all", "percent": 42, "resets_at": "2026-12-31T00:00:00Z"},
                {"kind": "weekly_model", "scope": {"model": {"display_name": "Fable"}}, "percent": 15, "resets_at": "2026-12-31T00:00:00Z"}
              ],
              "five_hour": {"utilization": 0, "resets_at": null},
              "seven_day": {"utilization": 42, "resets_at": "2026-12-31T00:00:00Z"}
            }
            """), plan: "Ultra")
        #expect(limits.plan == "Ultra")
        #expect(limits.session == nil)
        #expect(limits.weekly?.percent == 42)
        #expect(limits.model?.name == "Weekly Fable")
        #expect(limits.all.map(\.name) == ["Weekly", "Weekly Fable"])
        #expect(StatusRenderer.claudeGaugeValues(limits) == [42, 15])
    }

    @Test func parsesLegacyShapeAndSkipsNullFiveHour() throws {
        let withSession = ClaudeLimitsClient.parse(try json("""
            {"five_hour": {"utilization": 34, "resets_at": "2026-12-28T16:00:00Z"},
             "seven_day": {"utilization": 61, "resets_at": "2026-12-31T00:00:00Z"}}
            """), plan: "Max")
        #expect(withSession.session?.percent == 34)
        #expect(withSession.weekly?.percent == 61)
        #expect(StatusRenderer.claudeGaugeValues(withSession) == [34, 61])

        let withoutSession = ClaudeLimitsClient.parse(try json("""
            {"five_hour": {"utilization": null, "resets_at": null},
             "seven_day": {"utilization": 25, "resets_at": "2026-12-31T00:00:00Z"}}
            """), plan: "Ultra")
        #expect(withoutSession.session == nil)
        #expect(withoutSession.weekly?.percent == 25)
        #expect(StatusRenderer.claudeGaugeValues(withoutSession) == [25])
    }

    @Test func claudeGaugeValuesCompactsAbsentLimits() {
        #expect(StatusRenderer.claudeGaugeValues(nil) == [nil])
        #expect(StatusRenderer.claudeGaugeValues(ClaudeLimits(all: [], fetchedAt: Date())) == [nil])
        let full = ClaudeLimits(
            session: LimitEntry(id: "s", name: "Session (5h)", percent: 34),
            weekly: LimitEntry(id: "w", name: "Weekly", percent: 61),
            model: LimitEntry(id: "m", name: "Weekly Sonnet", percent: 48),
            all: [],
            fetchedAt: Date()
        )
        #expect(StatusRenderer.claudeGaugeValues(full) == [34, 61, 48])
    }
}
