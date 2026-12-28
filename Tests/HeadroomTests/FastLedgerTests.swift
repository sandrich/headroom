import Foundation
import Testing
@testable import Headroom

struct FastLedgerTests {
    @Test func simdNeedleMatchesAcrossChunkBoundaries() {
        let needle = SIMDNeedle(#""usage":{"#, off1: 4, off2: 8)
        for pad in [0, 1, 7, 15, 16, 17, 31, 32, 64] {
            let s = String(repeating: "x", count: pad) + #"{"usage":{"input":1}}"# + String(repeating: "y", count: pad)
            let bytes = Array(s.utf8)
            let hit = bytes.withUnsafeBufferPointer { needle.contained(in: $0.baseAddress!, count: $0.count) }
            #expect(hit, "expected match at pad \(pad)")
        }
        for miss in ["", "short", String(repeating: "g{", count: 40), #"{"usagx":{"input":1}}"#] {
            let bytes = Array(miss.utf8)
            let hit = bytes.withUnsafeBufferPointer { ptr in
                guard let base = ptr.baseAddress else { return false }
                return needle.contained(in: base, count: ptr.count)
            }
            #expect(!hit, "unexpected match in \(miss)")
        }
    }

    @Test func jsonPullHandlesEscapesNestedSkippingAndMalformedInput() {
        let line = #"{"ignored":[{"text":"quote \" and backslash \\\" and brace }"},{"nested":[1,true,null]}],"type":"assistant","timestamp":"2026-12-28T05:00:00.123Z","requestId":null,"message":{"id":"msg_esc","content":"hello \u0022world\u0022 \uD83D\uDE00","usage":{"input_tokens":12,"output_tokens":34,"cache_read_input_tokens":56,"cache_creation_input_tokens":78,"cache_creation":{"ephemeral_5m_input_tokens":70,"ephemeral_1h_input_tokens":8}},"model":"unsloth\/Qwen4-35B"}}"#
        let bytes = Array(line.utf8)
        var scratch: [UInt8] = []
        let rec = bytes.withUnsafeBufferPointer {
            Ledger.parseClaudeLine($0.baseAddress!, count: $0.count, scratch: &scratch)
        }
        #expect(rec != nil)
        #expect(rec?.key == "msg_esc:")
        #expect(rec?.parts.count == 1)
        #expect(rec?.parts[0].model == "unsloth/Qwen4-35B")
        #expect(rec?.parts[0].agg == Agg(input: 12, output: 34, cacheWrite5m: 70, cacheWrite1h: 8, cacheRead: 56, calls: 1))

        // Truncated / malformed JSON must fail cleanly without hanging or crashing.
        for bad in ["", "{", #"{"type":"assistant","message":{"#, #"{"type":"assistant","content":"unterminated"#] {
            let b = Array(bad.utf8)
            let r = b.withUnsafeBufferPointer { ptr -> Ledger.ClaudeRecord? in
                guard let base = ptr.baseAddress else { return nil }
                return Ledger.parseClaudeLine(base, count: ptr.count, scratch: &scratch)
            }
            #expect(r == nil)
        }
    }

    @Test func parseISO8601SecondsMatchesISOParse() throws {
        for s in ["2026-10-13T08:00:00Z", "2026-10-13T08:00:00.987Z", "2026-10-13T10:00:00+02:00",
                  "2026-10-13T02:30:00-05:30", "2024-02-29T23:59:59Z"] {
            let expected = try #require(ISO.parse(s))
            let bytes = Array(s.utf8)
            let got = bytes.withUnsafeBufferPointer { parseISO8601Seconds(ByteSpan(base: $0.baseAddress!, count: $0.count)) }
            #expect(got == Int(expected.timeIntervalSince1970))
        }
        for bad in ["", "2026-13-01T00:00:00Z", "2026-10-13T08:00:00", "2026-10-13T08:00:00+25:00"] {
            let bytes = Array(bad.utf8)
            let got = bytes.withUnsafeBufferPointer { ptr -> Int? in
                guard let base = ptr.baseAddress else { return nil }
                return parseISO8601Seconds(ByteSpan(base: base, count: ptr.count))
            }
            #expect(got == nil)
        }
    }

    @Test func claudeCompactScanDedupsStreamingBedrockAdvisorAndTailsIncrementally() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("claude-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let lines = [
            // Streamed message 1 (first chunk)
            #"{"type":"assistant","timestamp":"2026-12-28T05:00:00Z","requestId":"req_1","message":{"id":"msg_1","model":"claude-opus-5-5","usage":{"input_tokens":100,"output_tokens":20,"cache_read_input_tokens":500,"cache_creation_input_tokens":30,"cache_creation":{"ephemeral_5m_input_tokens":20,"ephemeral_1h_input_tokens":10}}}}"#,
            // Streamed message 1 (final chunk with advisor sub-call, and model placed after usage)
            #"{"type":"assistant","timestamp":"2026-12-28T05:00:05Z","requestId":"req_1","message":{"id":"msg_1","usage":{"input_tokens":100,"output_tokens":80,"cache_read_input_tokens":500,"cache_creation_input_tokens":30,"cache_creation":{"ephemeral_5m_input_tokens":20,"ephemeral_1h_input_tokens":10},"iterations":[{"type":"message","model":"claude-haiku-5-5","input_tokens":999,"output_tokens":999},{"type":"advisor","model":"claude-haiku-5-5","input_tokens":50,"output_tokens":10}]},"model":"claude-opus-5-5"}}"#,
            // Bedrock turn with mismatched cache_creation breakdown -> falls back to flat 5m total
            #"{"type":"assistant","timestamp":"2026-12-28T05:10:00Z","message":{"id":"msg_bdrk_7","model":"claude-sonnet-5-5","usage":{"input_tokens":200,"output_tokens":50,"cache_creation_input_tokens":40,"cache_creation":{"ephemeral_5m_input_tokens":1,"ephemeral_1h_input_tokens":1}}}}"#,
            // Synthetic model skipped
            #"{"type":"assistant","timestamp":"2026-12-28T05:12:00Z","message":{"id":"msg_syn","model":"<synthetic>","usage":{"input_tokens":999,"output_tokens":999}}}"#,
            // User line skipped
            #"{"type":"user","timestamp":"2026-12-28T05:13:00Z","message":{"content":"\"usage\":{\"input_tokens\":1}"}}"#,
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)

        let first = Ledger.scanClaudeFileCompact(url.path, from: 0)
        #expect(first.records.count == 2)

        let r0 = first.records[0]
        #expect(r0.key == "msg_1:req_1")
        let parts0 = Dictionary(uniqueKeysWithValues: r0.parts.map { ($0.model, $0.agg) })
        #expect(parts0["claude-opus-5-5"] == Agg(input: 100, output: 80, cacheWrite5m: 20, cacheWrite1h: 10, cacheRead: 500, calls: 1))
        #expect(parts0["claude-haiku-5-5"] == Agg(input: 50, output: 10, calls: 1))

        let r1 = first.records[1]
        #expect(r1.key == "msg_bdrk_7:")
        #expect(r1.parts[0].model == "bedrock/claude-sonnet-5-5")
        #expect(r1.parts[0].agg == Agg(input: 200, output: 50, cacheWrite5m: 40, cacheWrite1h: 0, cacheRead: 0, calls: 1))

        // Incremental tail: append one more turn and scan only from previous offset.
        let appended = #"{"type":"assistant","timestamp":"2026-12-28T06:00:00Z","requestId":"req_2","message":{"id":"msg_2","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":5}}}"# + "\n"
        let h = try FileHandle(forWritingTo: url)
        h.seekToEndOfFile(); h.write(Data(appended.utf8)); try h.close()

        let second = Ledger.scanClaudeFileCompact(url.path, from: first.offset)
        #expect(second.records.count == 1)
        #expect(second.records[0].key == "msg_2:req_2")
        #expect(second.offset > first.offset)
    }

    @Test func fastCacheWriterRoundTripsLosslesslyThroughJSONDecoder() throws {
        let mtime = Date(timeIntervalSinceReferenceDate: 788_123_456.25)
        let original = Ledger.State(
            version: 5,
            files: ["/tmp/quote\"and\\slash\nctrl\u{0007}.jsonl": Ledger.FileMark(offset: 123_456_789)],
            seen: [
                "msg_1:req_1": Ledger.Seen(
                    hour: 499_300,
                    parts: ["claude-opus-5-5": Agg(input: 10, output: 20, cacheWrite5m: 30, cacheWrite1h: 40, cacheRead: 50, calls: 1)]
                ),
            ],
            hours: [
                499_300: [
                    "claude-opus-5-5": Agg(input: 10, output: 20, cacheWrite5m: 30, cacheWrite1h: 40, cacheRead: 50, calls: 1),
                    "bedrock/claude-sonnet-5-5": Agg(input: 1, output: 2, calls: 1),
                ],
            ],
            grok: [
                "/tmp/grok/usage.json": Ledger.GrokFile(
                    mtime: mtime,
                    turns: [Ledger.GrokTurn(key: "k1", hour: 499_300, model: "grok-4.6",
                                            agg: Agg(input: 5, output: 6, calls: 2, costTicks: 25_000_000_000))]
                ),
            ],
            codex: [
                "/tmp/codex/r.jsonl": Ledger.CodexFile(
                    offset: 4096, model: "gpt-6.3-astra",
                    turns: [Ledger.CodexTurn(key: "resp_1", hour: 499_300, model: "gpt-6.3-astra", agg: Agg(input: 100, output: 25, calls: 1))]
                ),
            ],
            opencode: [
                "oc_1": Ledger.CodexTurn(key: "oc_1", hour: 499_300, model: "glm-5.3", agg: Agg(input: 7, output: 8, calls: 1)),
            ],
            opencodeUpdated: 1_798_434_000_000,
            antigravity: [
                "/tmp/agy/transcript.jsonl": Ledger.CodexFile(
                    offset: 8192, model: "gemini-4-neon",
                    turns: [Ledger.CodexTurn(key: "c1:1", hour: 499_300, model: "gemini-4-neon", agg: Agg(input: 300, output: 50, cacheRead: 1000, calls: 1))]
                ),
            ]
        )

        let data = Ledger.encodeStateJSON(original)
        let decoded = try JSONDecoder().decode(Ledger.State.self, from: data)
        #expect(decoded == original)
    }

    @Test func parMapDynamicPreservesOrderAcrossSizes() {
        #expect(parMapDynamic([Int](), chunkSize: 4) { $0 * 2 } == [])
        #expect(parMapDynamic([7], chunkSize: 4) { $0 * 2 } == [14])
        let input = Array(0..<100)
        let output = parMapDynamic(input, chunkSize: 4) { $0 * 3 + 1 }
        #expect(output == input.map { $0 * 3 + 1 })
    }
}
