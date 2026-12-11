import Foundation
import Testing
@testable import Headroom

struct AntigravityTests {
    private func json(_ s: String) throws -> [String: Any] {
        try #require(AntigravityClient.decodeJSON(Data(s.utf8)))
    }

    @Test func parsesGroupsAndOrdersShortWindowFirst() throws {
        let l = try AntigravityClient.parse(try json("""
            {
              "status": "SUCCESS",
              "command": {
                "name": "usage",
                "data": {
                  "groups": [
                    {
                      "name": "Gemini Models",
                      "buckets": [
                        {"id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly",
                         "remaining_fraction": 0.78, "reset_time": "2026-12-18T10:38:27Z"},
                        {"id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h",
                         "remaining_fraction": 0.89, "reset_time": "2026-12-12T01:38:27Z"}
                      ]
                    },
                    {
                      "name": "Claude and GPT models",
                      "buckets": [
                        {"id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly",
                         "remaining_fraction": 0.99, "reset_time": "2026-12-18T20:38:28Z"},
                        {"id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h",
                         "remaining_fraction": 0.98, "reset_time": "2026-12-12T01:38:28Z"}
                      ]
                    }
                  ]
                }
              }
            }
            """))

        #expect(l.groups.map(\.name) == ["Gemini", "Claude & GPT"])
        #expect(l.groups[0].limits.map(\.name) == ["Session (5h)", "Weekly"])
        #expect(abs(l.groups[0].limits[0].percent - 11) < 0.001)
        #expect(abs(l.groups[0].limits[1].percent - 22) < 0.001)
        #expect(l.groups[0].limits[0].window == 5.0 * 3600)
        #expect(l.groups[0].limits[1].window == 7.0 * 86400)
        #expect(l.groups[0].limits[0].resetsAt == ISO.parse("2026-12-12T01:38:27Z"))

        let rows = l.rows()
        #expect(rows.map { $0[0].entry.name } == ["Session (5h)", "Weekly"])
        #expect(rows[0].map(\.group) == [0, 1])
        #expect(abs(rows[0][1].entry.percent - 2) < 0.001)
        #expect(abs(rows[1][1].entry.percent - 1) < 0.001)

        #expect(l.all.map(\.name) == ["Gemini · 5h", "Gemini · Weekly", "Claude & GPT · 5h", "Claude & GPT · Weekly"])
    }

    @Test func clampsOutOfRangeFractionsAndSkipsNonFractionBuckets() throws {
        let l = try AntigravityClient.parse(try json("""
            {"status": "SUCCESS", "command": {"data": {"groups": [{
              "name": "Gemini Models",
              "buckets": [
                {"id": "over", "window": "5h", "remaining_fraction": -0.2},
                {"id": "under", "window": "weekly", "remaining_fraction": 1.3},
                {"id": "count", "name": "Daily count", "remaining_count": 50}
              ]
            }]}}}
            """))
        #expect(l.groups[0].limits.map(\.id) == ["over", "under"])
        #expect(l.groups[0].limits.map(\.percent) == [100, 0])
    }

    @Test func decodesJSONAfterLeadingOutput() throws {
        let obj = try #require(AntigravityClient.decodeJSON(Data("Fetching usage...\n{\"status\":\"SUCCESS\"}\n".utf8)))
        #expect(obj.string("status") == "SUCCESS")
    }

    @Test func classifiesUnconfiguredErrors() {
        for msg in ["agy usage is not available with a Gemini API key", "User is not logged in", "unknown command \"usage\""] {
            if case ClientError.notConfigured = AntigravityClient.cliError(msg) {
            } else {
                Issue.record("Expected notConfigured for: \(msg)")
            }
        }
        if case ClientError.notLoggedIn(let m) = AntigravityClient.cliError("network timeout\nmore details") {
            #expect(m == "network timeout")
        } else {
            Issue.record("Expected notLoggedIn for transient error")
        }
    }

    @Test func rejectsEmptyOrFailedPayload() throws {
        #expect(throws: ClientError.self) {
            _ = try AntigravityClient.parse(try json(#"{"status": "SUCCESS", "command": {"data": {"groups": []}}}"#))
        }
        #expect(throws: ClientError.self) {
            _ = try AntigravityClient.parse(try json(#"{"status": "ERROR", "error": "not logged in"}"#))
        }
    }
}
