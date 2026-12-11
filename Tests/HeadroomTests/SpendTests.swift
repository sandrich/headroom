import Foundation
import Testing
@testable import Headroom

struct SpendTests {
    private func json(_ s: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any])
    }

    @Test func claudeSpendInMinorUnits() throws {
        let s = try #require(ClaudeLimitsClient.parseSpend(try json("""
            {"spend": {"enabled": true, "used": {"amount_minor": 12468, "exponent": 2, "currency": "USD"},
                       "limit": {"amount_minor": 20000, "exponent": 2, "currency": "USD"}}}
            """)))
        #expect(s.name == "Usage credits")
        #expect(abs(s.percent - 62.34) < 0.001)
        #expect(s.note == "$124.68 of $200.00")
        #expect(s.resetsAt == nil)
    }

    @Test func claudeSpendMissingEnabledDefaultsToOnAndNonUSD() throws {
        let s = try #require(ClaudeLimitsClient.parseSpend(try json("""
            {"spend": {"used": {"amount_minor": 3000, "exponent": 2, "currency": "EUR"},
                       "limit": {"amount_minor": 5000, "currency": "EUR"}}}
            """)))
        #expect(s.percent == 60)
        #expect(s.note == "30.00 EUR of 50.00 EUR")
    }

    @Test func claudeSpendExplicitlyDisabled() throws {
        let s = try #require(ClaudeLimitsClient.parseSpend(try json("""
            {"spend": {"enabled": false, "used": {"amount_minor": 1000, "currency": "USD"},
                       "limit": {"amount_minor": 5000, "currency": "USD"}}}
            """)))
        #expect(s.percent == 20)
        #expect(s.note == "$10.00 of $50.00, turned off")
    }

    @Test func claudeSpendWithoutLimitFallsThroughToExtraUsage() throws {
        let s = try #require(ClaudeLimitsClient.parseSpend(try json("""
            {"spend": {"enabled": true, "balance": {"amount_minor": 500}},
             "extra_usage": {"is_enabled": true, "monthly_limit": 20000, "used_credits": 5000}}
            """)))
        #expect(s.percent == 25)
        #expect(s.note == "$50.00 of $200.00")
    }

    @Test func claudeOlderExtraUsageShape() throws {
        let s = try #require(ClaudeLimitsClient.parseSpend(try json("""
            {"extra_usage": {"is_enabled": false, "monthly_limit": 20000, "used_credits": 25000, "currency": "USD "}}
            """)))
        #expect(s.percent == 100) // clamped
        #expect(s.note == "$250.00 of $200.00, turned off")
    }

    @Test func claudeFallsBackToServerPercent() throws {
        let s = try #require(ClaudeLimitsClient.parseSpend(try json("""
            {"extra_usage": {"is_enabled": true, "monthly_limit": 10000, "utilization": 12.5}}
            """)))
        #expect(s.percent == 12.5)
        #expect(s.note == "$100.00 limit")
    }

    @Test func moneyEscapesCurrencyFormatSpecifiers() {
        #expect(Fmt.money(12.5, currency: "USD") == "$12.50")
        #expect(Fmt.money(12.5, currency: "EUR") == "12.50 EUR")
        #expect(Fmt.money(12.5, currency: "%s%@100%") == "12.50 %s%@100%")
    }

    @Test(arguments: [
        #"{}"#,
        #"{"spend": null}"#,
        #"{"extra_usage": {"is_enabled": false, "monthly_limit": null, "used_credits": null}}"#,
        #"{"extra_usage": {"is_enabled": true, "monthly_limit": 0, "used_credits": 0}}"#,
        #"{"spend": {"enabled": true, "balance": {"amount_minor": 500}}}"#,
        #"{"spend": {"enabled": true, "used": 30, "cap": {"money": {"amount_minor": 5000}}}}"#,
    ])
    func claudeNoSpendLimit(_ body: String) throws {
        #expect(ClaudeLimitsClient.parseSpend(try json(body)) == nil)
    }
}
