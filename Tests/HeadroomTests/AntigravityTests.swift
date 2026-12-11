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

    @Test func normalizesEffortSuffixes() {
        #expect(Ledger.normalizeAntigravityModel("gemini-4-neon-xhigh") == "gemini-4-neon")
        #expect(Ledger.normalizeAntigravityModel("gemini-4-hydrogen-tiered-high") == "gemini-4-hydrogen")
        #expect(Ledger.normalizeAntigravityModel("claude-opus-5-5-high") == "claude-opus-5-5")
        #expect(Ledger.normalizeAntigravityModel("gemini-4-neon") == "gemini-4-neon")
    }

    @Test func parsesTranscriptIncrementallyAndInheritsCheckpointModel() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agy-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try [
            #"{"step_index":0,"type":"USER_INPUT","created_at":"2026-12-11T21:36:33Z","content":"hi"}"#,
            #"{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-12-11T21:36:33Z","model":"gemini-4-neon-xhigh","input_tokens":10000,"cache_read_tokens":0,"output_tokens":200}"#,
            #"{"step_index":2,"type":"GENERIC","created_at":"2026-12-11T21:36:36Z","content":"tool output"}"#,
            #"{"step_index":3,"type":"PLANNER_RESPONSE","created_at":"2026-12-11T21:36:38Z","model":"gemini-4-neon-high","input_tokens":3000,"cache_read_tokens":8000,"output_tokens":250}"#,
            #"{"step_index":4,"type":"CHECKPOINT","created_at":"2026-12-11T22:05:00Z","input_tokens":4000,"cache_read_tokens":500000,"output_tokens":8000}"#,
        ].map { $0 + "\n" }.joined().write(to: url, atomically: true, encoding: .utf8)

        var model = "gemini"
        var turns: [Ledger.CodexTurn] = []
        var offset = Ledger.parseAntigravityTranscript(url.path, conversationId: "conv1", model: &model, into: &turns)
        #expect(turns.map(\.key) == ["conv1:1", "conv1:3", "conv1:4"])
        #expect(turns.map(\.model) == ["gemini-4-neon", "gemini-4-neon", "gemini-4-neon"])
        #expect(turns[1].agg.input == 3000 && turns[1].agg.cacheRead == 8000 && turns[1].agg.output == 250 && turns[1].agg.total == 11250)
        #expect(turns[2].agg.total == 512000 && turns[2].hour - turns[0].hour == 1)

        // Append another step with a different model; only the new bytes are read.
        let more = (#"{"step_index":5,"type":"PLANNER_RESPONSE","created_at":"2026-12-11T22:10:00Z","model":"claude-opus-5-5-high","input_tokens":500,"cache_read_tokens":1000,"output_tokens":50}"# + "\n").data(using: .utf8)!
        let h = try FileHandle(forWritingTo: url)
        h.seekToEndOfFile(); h.write(more); try h.close()
        let size = try #require((try FileManager.default.attributesOfItem(atPath: url.path))[.size] as? UInt64)
        offset = Ledger.parseAntigravityTranscript(url.path, from: offset, conversationId: "conv1", model: &model, into: &turns)
        #expect(turns.map(\.key) == ["conv1:1", "conv1:3", "conv1:4", "conv1:5"])
        #expect(turns[3].model == "claude-opus-5-5" && offset == size)
    }

    @Test func scansAntigravityBrainIncrementally() throws {
        let fm = FileManager.default
        let tmp = try #require(try fm.temporaryDirectory.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
        let root = URL(fileURLWithPath: tmp).appendingPathComponent("agy-brain-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        func transcript(_ id: String) throws -> URL {
            let dir = root.appendingPathComponent("\(id)/.system_generated/logs")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appendingPathComponent("transcript.jsonl")
        }
        func line(_ step: Int) -> Data {
            Data((#"{"step_index":\#(step),"type":"PLANNER_RESPONSE","created_at":"2026-12-11T21:36:33Z","model":"gemini-4-neon-xhigh","input_tokens":100,"cache_read_tokens":50,"output_tokens":10}"# + "\n").utf8)
        }
        func keys(_ files: [String: Ledger.CodexFile]) -> [String] { files.values.flatMap(\.turns).map(\.key).sorted() }

        let a = try transcript("conv-a")
        try line(1).write(to: a)
        var files: [String: Ledger.CodexFile] = [:]
        var hot = Set<String>()
        #expect(Ledger.scanAntigravity(roots: [root], full: true, files: &files, hot: &hot).changed == 1)
        #expect(hot == [a.path] && keys(files) == ["conv-a:1"])

        // Append to existing hot conversation and create a brand-new conversation.
        let h = try FileHandle(forWritingTo: a)
        h.seekToEndOfFile(); h.write(line(2)); try h.close()
        try line(1).write(to: try transcript("conv-b"))

        let r = Ledger.scanAntigravity(roots: [root], full: false, files: &files, hot: &hot)
        #expect(r.changed == 2 && keys(files) == ["conv-a:1", "conv-a:2", "conv-b:1"] && hot.count == 2)
        #expect(Ledger.scanAntigravity(roots: [root], full: false, files: &files, hot: &hot).changed == 0)
    }
}
