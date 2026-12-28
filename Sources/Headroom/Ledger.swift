import Foundation
import SQLite3

// MARK: - Aggregates

struct Agg: Codable, Equatable {
    var input = 0
    var output = 0
    var cacheWrite5m = 0
    var cacheWrite1h = 0
    var cacheRead = 0
    var calls = 0
    /// Exact provider cost in 1e-10 USD ticks (Grok reports this; Claude cost comes from pricing).
    var costTicks: Int?

    var total: Int { input + output + cacheWrite5m + cacheWrite1h + cacheRead }

    /// Field-wise growth from `old` to self (never negative); used when a streamed message is logged again.
    func growth(from old: Agg) -> Agg {
        Agg(input: max(input - old.input, 0), output: max(output - old.output, 0),
            cacheWrite5m: max(cacheWrite5m - old.cacheWrite5m, 0), cacheWrite1h: max(cacheWrite1h - old.cacheWrite1h, 0),
            cacheRead: max(cacheRead - old.cacheRead, 0), calls: 0)
    }

    func maxed(with o: Agg) -> Agg {
        Agg(input: max(input, o.input), output: max(output, o.output), cacheWrite5m: max(cacheWrite5m, o.cacheWrite5m),
            cacheWrite1h: max(cacheWrite1h, o.cacheWrite1h), cacheRead: max(cacheRead, o.cacheRead), calls: max(calls, o.calls))
    }

    mutating func add(_ o: Agg) {
        input += o.input; output += o.output
        cacheWrite5m += o.cacheWrite5m; cacheWrite1h += o.cacheWrite1h
        cacheRead += o.cacheRead; calls += o.calls
        if let t = o.costTicks { costTicks = (costTicks ?? 0) + t }
    }
}

struct Totals {
    var tokens = 0
    var cost = 0.0
}

struct DayBar: Identifiable {
    var id: String { "\(day.timeIntervalSince1970)-\(family)" }
    var day: Date
    var family: String
    var tokens: Int
    var cost: Double
}

struct ModelRow: Identifiable {
    var id: String { model }
    var model: String
    var tokens: Int
    var cost: Double?
}

struct UsageSummary {
    var today = Totals()
    var week = Totals()
    var month = Totals()
    var window: Totals?
    var bars: [DayBar] = []
    var models: [ModelRow] = []
    var monthStart = Date()
}

extension UsageSummary {
    /// Adds two providers' summaries; the 5h window is Claude-only and comes from `a`.
    /// Overlapping `(day, family)` bars and model rows (for example Claude models run via Antigravity) are merged.
    static func combine(_ a: UsageSummary?, _ b: UsageSummary?) -> UsageSummary? {
        guard var r = a ?? b else { return nil }
        guard let a, let b else { return r }
        func add(_ x: Totals, _ y: Totals) -> Totals { Totals(tokens: x.tokens + y.tokens, cost: x.cost + y.cost) }
        r.today = add(a.today, b.today)
        r.week = add(a.week, b.week)
        r.month = add(a.month, b.month)
        var barsById: [String: DayBar] = [:]
        for bar in a.bars + b.bars {
            if var existing = barsById[bar.id] {
                existing.tokens += bar.tokens
                existing.cost += bar.cost
                barsById[bar.id] = existing
            } else {
                barsById[bar.id] = bar
            }
        }
        r.bars = barsById.values.sorted { ($0.day, $0.family) < ($1.day, $1.family) }
        var modelsById: [String: ModelRow] = [:]
        for row in a.models + b.models {
            if var existing = modelsById[row.id] {
                existing.tokens += row.tokens
                existing.cost = (existing.cost != nil && row.cost != nil) ? existing.cost! + row.cost! : nil
                modelsById[row.id] = existing
            } else {
                modelsById[row.id] = row
            }
        }
        r.models = modelsById.values.sorted { $0.tokens > $1.tokens }
        return r
    }
}

func modelFamily(_ model: String) -> String {
    let m = model.lowercased()
    for f in ["opus", "fable", "sonnet", "haiku", "mythos"] where m.contains(f) { return f.prefix(1).uppercased() + f.dropFirst() }
    if m.hasPrefix("grok") { return "Grok" }
    if m.hasPrefix("glm") { return "GLM" }
    if m.hasPrefix("gpt") { return "GPT" }
    if m.hasPrefix("gemini") { return "Gemini" }
    return model
}

// MARK: - Pricing (LiteLLM table, cached daily)

struct Price: Codable {
    var input: Double
    var output: Double
    var cacheWrite: Double
    var cacheWrite1h: Double
    var cacheRead: Double
}

final class Pricing {
    static let shared = Pricing()
    private let lock = NSLock()
    private var table: [String: Price] = [:]
    private var _revision = 0
    /// Incremented whenever the price table finishes downloading, so Ledger invalidates cached summaries.
    var revision: Int { lock.withLock { _revision } }
    private let file = appSupportDir.appendingPathComponent("pricing.json")
    private let source = URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!

    func load() {
        if let data = try? Data(contentsOf: file), let t = try? JSONDecoder().decode([String: Price].self, from: data) {
            lock.withLock { table = t }
        }
        let age = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            .map { -$0.timeIntervalSinceNow } ?? .infinity
        // A table cached before newer providers' prices were kept lacks their prefixes; fetch it again.
        if age > 86400 || !table.keys.contains(where: { $0.hasPrefix("zai/") }) || !table.keys.contains(where: { $0.hasPrefix("gpt-") })
            || !table.keys.contains(where: { $0.hasPrefix("gemini/") }) { Task.detached { await self.download() } }
    }

    private func download() async {
        guard let (data, _) = try? await URLSession.shared.data(from: source),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        var t: [String: Price] = [:]
        // Bedrock ids (`anthropic.claude-...`, `au.anthropic.claude-...-v1:0`) carry regional prices.
        // `zai/glm-...` prices OpenCode GLM models; `gpt-...` Codex models; `gemini/...` / `gemini-...` Antigravity models.
        for (k, v) in json where k.hasPrefix("claude") || k.contains("anthropic.claude") || k.hasPrefix("zai/")
            || k.hasPrefix("gpt-") || k.hasPrefix("gemini-") || k.hasPrefix("gemini/") {
            guard let v = v as? [String: Any], let input = v.double("input_cost_per_token"),
                  let output = v.double("output_cost_per_token") else { continue }
            let write = v.double("cache_creation_input_token_cost") ?? input * 1.25
            t[k] = Price(input: input, output: output, cacheWrite: write,
                         cacheWrite1h: v.double("cache_creation_input_token_cost_above_1hr") ?? input * 2,
                         cacheRead: v.double("cache_read_input_token_cost") ?? input * 0.1)
        }
        guard !t.isEmpty else { return }
        lock.withLock { table = t; resolved = [:]; _revision += 1 }
        if let data = try? JSONEncoder().encode(t) { try? data.write(to: file, options: .atomic) }
    }

    private var resolved: [String: Price?] = [:]

    func cost(model: String, _ a: Agg) -> Double? {
        if let ticks = a.costTicks { return Double(ticks) / 1e10 }
        let p: Price? = lock.withLock {
            if let hit = resolved[model] { return hit }
            var p = table[model]
            // bedrock/claude-sonnet-5, au.anthropic.claude-haiku-4-5-20251001-v1:0 -> claude-...
            var base = model.hasPrefix(Ledger.bedrockPrefix) ? String(model.dropFirst(Ledger.bedrockPrefix.count)) : model
            if let r = base.range(of: "anthropic.") { base = String(base[r.upperBound...]) }
            if let r = base.range(of: #"-v\d+(:\d+)?$"#, options: .regularExpression) { base = String(base[..<r.lowerBound]) }
            if p == nil { p = table[base] ?? table["gemini/" + base] ?? table["zai/" + base] }
            // claude-haiku-4-5-20251001 -> claude-haiku-4-5
            if p == nil, let r = base.range(of: #"-\d{8}$"#, options: .regularExpression) { p = table[String(base[..<r.lowerBound])] }
            // gemini-4-neon-xhigh -> gemini-4-neon
            if p == nil {
                let norm = Ledger.normalizeAntigravityModel(base)
                if norm != base { p = table[norm] ?? table["gemini/" + norm] }
            }
            if !table.isEmpty { resolved[model] = p }
            return p
        }
        guard let p else { return nil }
        return Double(a.input) * p.input + Double(a.output) * p.output + Double(a.cacheWrite5m) * p.cacheWrite
            + Double(a.cacheWrite1h) * p.cacheWrite1h + Double(a.cacheRead) * p.cacheRead
    }
}

// MARK: - Ledger

/// Incremental token ledger over Claude Code transcripts, Grok session usage files, Codex rollouts and the OpenCode database.
/// Claude: tail-reads ~/.claude/projects/**/*.jsonl by byte offset, dedupes on message id + request id
/// (same rule as ccusage), and buckets per hour and model. State is cached on disk so relaunches are instant.
/// Turns Claude Code ran through AWS Bedrock (message ids `msg_bdrk_...`) are kept apart under `bedrock/<model>`.
final class Ledger {
    static let bedrockPrefix = "bedrock/"

    struct FileMark: Codable, Equatable { var offset: UInt64 }
    /// What has been counted for one message id + request id, per model.
    struct Seen: Codable, Equatable { var hour: Int; var parts: [String: Agg] }
    struct State: Codable, Equatable {
        var version = 5
        var files: [String: FileMark] = [:]
        var seen: [String: Seen] = [:]
        var hours: [Int: [String: Agg]] = [:]
        // Added after version 5 as optionals, so an older cache still loads without a re-index.
        var grok: [String: GrokFile]?
        var codex: [String: CodexFile]?
        var opencode: [String: CodexTurn]?
        var opencodeUpdated: Int64?
        var antigravity: [String: CodexFile]?
    }
    struct GrokTurn: Codable, Equatable { var key: String; var hour: Int; var model: String; var agg: Agg }
    struct GrokFile: Codable, Equatable { var mtime: Date; var turns: [GrokTurn] }
    struct CodexTurn: Codable, Equatable { var key: String; var hour: Int; var model: String; var agg: Agg }
    struct CodexFile: Codable, Equatable { var offset: UInt64 = 0; var model = "gpt"; var turns: [CodexTurn] = [] }
    struct ClaudeRecord {
        var hasId: Bool
        var key: String
        var hour: Int
        var parts: [(model: String, agg: Agg)]
    }
    private static let usageNeedle = SIMDNeedle(#""usage":{"#, off1: 4, off2: 8)
    private static let codexNeedle1 = SIMDNeedle(#""turn_context""#, off1: 6, off2: 12)
    private static let codexNeedle2 = SIMDNeedle(#""token_usage_record""#, off1: 13, off2: 18)
    private static let antigravityNeedle = SIMDNeedle(#""input_tokens":"#, off1: 7, off2: 14)

    static let retentionDays = 32

    private let queue = DispatchQueue(label: "headroom.ledger", qos: .utility)
    private var state = State()
    private var loaded = false
    private var dirty = false
    private var lastSave = Date.distantPast
    private var grokFiles: [String: GrokFile] = [:]
    private var codexFiles: [String: CodexFile] = [:]
    private var antigravityFiles: [String: CodexFile] = [:]
    private var opencodeHours: [Int: [String: Agg]] = [:]
    private var opencodeStamp = Date.distantPast
    /// OpenCode messages by id, read incrementally by time_updated; the hour buckets are rebuilt from them.
    private var opencodeTurns: [String: CodexTurn] = [:]
    private var opencodeUpdated: Int64 = 0
    /// Transcripts modified in the last two hours; tailed on every refresh between full scans.
    private var hotFiles: Set<String> = []
    /// Grok usage files, Codex rollouts and Antigravity transcripts to re-stat between full scans, like `hotFiles`.
    private var grokHot: Set<String> = []
    private var codexHot: Set<String> = []
    private var antigravityHot: Set<String> = []
    private var lastFullScan = Date.distantPast
    /// Newest transcript write seen (Claude, Grok, Codex, OpenCode or Antigravity), used to tell when an agent is working.
    private var lastActivity = Date.distantPast
    private var changeCounter = 0
    private var lastSummaryKey = ""
    private var cachedSummaries: (UsageSummary, UsageSummary, UsageSummary, UsageSummary, UsageSummary, UsageSummary)?
    private let cacheFile = appSupportDir.appendingPathComponent("claude-ledger.json")

    /// Cowork session transcript folders, found on each full scan.
    private var coworkRoots: [URL] = []

    private var claudeRoots: [URL] {
        [homeDir.appendingPathComponent(".claude/projects"), homeDir.appendingPathComponent(".config/claude/projects")] + coworkRoots
            + ClaudeLimitsClient.configDirs().map { $0.appendingPathComponent("projects") }
    }

    /// The desktop app runs each Cowork session with its own Claude Code config folder under
    /// local-agent-mode-sessions. Only its `.claude/projects` transcripts are read; the audit.jsonl next to them
    /// repeats the same messages.
    private static func findCoworkRoots() -> [URL] {
        let fm = FileManager.default
        var out: [URL] = []
        func walk(_ dir: URL, depth: Int) {
            let projects = dir.appendingPathComponent(".claude/projects")
            if fm.fileExists(atPath: projects.path) { out.append(projects); return }
            guard depth < 4, let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                                                                     options: [.skipsHiddenFiles]) else { return }
            for item in items where (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                walk(item, depth: depth + 1)
            }
        }
        for app in ["Claude", "Claude-3p"] {
            walk(homeDir.appendingPathComponent("Library/Application Support/\(app)/local-agent-mode-sessions"), depth: 0)
        }
        return out
    }

    /// Scans for new data and returns summaries. `progress` reports indexing on first run.
    func refresh(windowStart: Date?, progress: @escaping (String?) -> Void,
                 completion: @escaping (_ claude: UsageSummary, _ grok: UsageSummary, _ bedrock: UsageSummary,
                                        _ opencode: UsageSummary, _ codex: UsageSummary, _ antigravity: UsageSummary,
                                        _ lastActivity: Date) -> Void) {
        queue.async { [self] in
            if !loaded { loadCache(); loaded = true }
            let full = Date().timeIntervalSince(lastFullScan) >= 300
            if full {
                scanClaude(progress: progress)
                scanGrok(full: true)
                scanCodex(full: true)
                scanAntigravity(full: true)
                scanOpenCode()
                lastFullScan = Date()
            } else {
                discoverNewFiles()
                tailHotFiles()
                scanGrok(full: false)
                scanCodex(full: false)
                scanAntigravity(full: false)
                scanOpenCode()
            }
            // Encoding the cache is the most expensive step, so only persist occasionally (and on quit).
            if dirty, lastSave == .distantPast || Date().timeIntervalSince(lastSave) > 600 {
                saveCache()
            }
            progress(nil)
            // Summaries only change with new data, fresh pricing, a new window, or a new day.
            let key = "\(changeCounter)|\(Pricing.shared.revision)|\(windowStart?.timeIntervalSince1970 ?? 0)|\(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970)"
            if key != lastSummaryKey || cachedSummaries == nil {
                cachedSummaries = (Self.summarize(claudeHours(bedrock: false), windowStart: windowStart),
                                   Self.summarize(grokHours(), windowStart: nil),
                                   Self.summarize(claudeHours(bedrock: true), windowStart: nil),
                                   Self.summarize(opencodeHours, windowStart: nil),
                                   Self.summarize(codexHours(), windowStart: nil),
                                   Self.summarize(antigravityHours(), windowStart: nil))
                lastSummaryKey = key
            }
            let c = cachedSummaries!
            completion(c.0, c.1, c.2, c.3, c.4, c.5, lastActivity)
        }
    }

    func flush() {
        queue.sync { if dirty { saveCache() } }
    }

    // MARK: Claude

    private func scanClaude(progress: (String?) -> Void) {
        let cutoff = Date().addingTimeInterval(-Double(Self.retentionDays) * 86400)
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        var candidates: [(String, UInt64)] = []
        var present = Set<String>()
        var hot = Set<String>()
        let hotCutoff = Date().addingTimeInterval(-2 * 3600)
        coworkRoots = Self.findCoworkRoots()

        for root in claudeRoots {
            guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in en where url.pathExtension == "jsonl" {
                guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true,
                      let mtime = v.contentModificationDate, mtime >= cutoff else { continue }
                let path = url.path
                present.insert(path)
                if mtime >= hotCutoff { hot.insert(path); lastActivity = max(lastActivity, mtime) }
                let size = UInt64(v.fileSize ?? 0)
                if state.files[path]?.offset != size { candidates.append((path, size)) }
            }
        }

        hotFiles = hot
        let initial = state.files.isEmpty
        if candidates.count > 1 {
            if initial { progress("Indexing \(candidates.count) Claude logs") }
            let work: [(path: String, offset: UInt64)] = candidates.map { (path, size) in
                var offset = state.files[path]?.offset ?? 0
                if size < offset { offset = 0 } // rewritten file; dedupe keys prevent double counting
                return (path, offset)
            }
            let scanned = parMapDynamic(work, chunkSize: 4) { item in
                Self.scanClaudeFileCompact(item.path, from: item.offset)
            }
            for item in scanned {
                for rec in item.records { foldClaudeRecord(rec) }
                state.files[item.path] = FileMark(offset: item.offset)
                dirty = true
            }
        } else {
            for (path, size) in candidates {
                var offset = state.files[path]?.offset ?? 0
                if size < offset { offset = 0 }
                offset = ingestClaudeFile(path, from: offset)
                state.files[path] = FileMark(offset: offset)
                dirty = true
            }
        }

        // Forget files that aged out or were removed, and prune old buckets and dedupe keys.
        let stale = state.files.keys.filter { !present.contains($0) }
        if !stale.isEmpty { stale.forEach { state.files.removeValue(forKey: $0) }; dirty = true }
        let minHour = Int(cutoff.timeIntervalSince1970 / 3600)
        if state.hours.keys.contains(where: { $0 < minHour }) {
            state.hours = state.hours.filter { $0.key >= minHour }
            state.seen = state.seen.filter { $0.value.hour >= minHour }
            dirty = true
        }
    }

    /// Cheap new-file check between full scans: only lists project folders touched in the last two hours.
    private func discoverNewFiles() {
        let hotCutoff = Date().addingTimeInterval(-2 * 3600)
        let fm = FileManager.default
        func recent(_ url: URL) -> Bool {
            ((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) >= hotCutoff
        }
        for root in claudeRoots {
            guard let projects = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for dir in projects where recent(dir) {
                guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
                for f in items where f.pathExtension == "jsonl" && !hotFiles.contains(f.path) && recent(f) {
                    hotFiles.insert(f.path)
                }
            }
        }
        // Subagent transcripts live next to their parent session.
        for path in hotFiles where path.hasSuffix(".jsonl") && !path.contains("/subagents/") {
            let sub = URL(fileURLWithPath: String(path.dropLast(6))).appendingPathComponent("subagents")
            guard recent(sub), let items = try? fm.contentsOfDirectory(at: sub, includingPropertiesForKeys: nil) else { continue }
            for f in items where f.pathExtension == "jsonl" { hotFiles.insert(f.path) }
        }
    }

    private func tailHotFiles() {
        for path in hotFiles {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attrs[.size] as? NSNumber)?.uint64Value else { continue }
            if let m = attrs[.modificationDate] as? Date { lastActivity = max(lastActivity, m) }
            var offset = state.files[path]?.offset ?? 0
            if size == offset { continue }
            if size < offset { offset = 0 }
            state.files[path] = FileMark(offset: ingestClaudeFile(path, from: offset))
            dirty = true
        }
    }

    private func ingestClaudeFile(_ path: String, from offset: UInt64) -> UInt64 {
        var scratch: [UInt8] = []
        return scanMappedLines(path, from: offset) { base, len in
            if Self.usageNeedle.contained(in: base, count: len),
               let rec = Self.parseClaudeLine(base, count: len, scratch: &scratch) {
                foldClaudeRecord(rec)
            }
        }
    }

    /// Scans one Claude transcript from `offset` and collapses intra-file streaming duplicates.
    /// Pure value function so `scanClaude` can run it across cores with zero locking.
    static func scanClaudeFileCompact(_ path: String, from offset: UInt64) -> (path: String, offset: UInt64, records: [ClaudeRecord]) {
        var compact: [ClaudeRecord] = []
        var idxByKey: [String: Int] = [:]
        var scratch: [UInt8] = []
        let endOffset = scanMappedLines(path, from: offset) { base, len in
            guard usageNeedle.contained(in: base, count: len),
                  let rec = parseClaudeLine(base, count: len, scratch: &scratch) else { return }
            if !rec.hasId {
                compact.append(rec)
            } else if let ci = idxByKey[rec.key] {
                for p in rec.parts {
                    var found = false
                    for i in 0..<compact[ci].parts.count where compact[ci].parts[i].model == p.model {
                        compact[ci].parts[i].agg = compact[ci].parts[i].agg.maxed(with: p.agg)
                        found = true
                        break
                    }
                    if !found { compact[ci].parts.append(p) }
                }
            } else {
                idxByKey[rec.key] = compact.count
                compact.append(rec)
            }
        }
        return (path, endOffset, compact)
    }

    /// Zero-copy pull parser for one Claude assistant transcript line (skips `content` in-place).
    static func parseClaudeLine(_ base: UnsafePointer<UInt8>, count: Int, scratch: inout [UInt8]) -> ClaudeRecord? {
        var p = JSONPull(base, count: count)
        guard p.enterObject() else { return nil }

        var sawType = false
        var tsSpan: ByteSpan?
        var reqId: String?
        var hasMsg = false
        var msgId: String?
        var model: String?
        var hasUsage = false
        var usageAgg = Agg()
        var subParts: [(model: String, agg: Agg)] = []

        while let k = p.nextKey() {
            if k.equalsASCII("type") {
                guard let t = p.readOptRawSpan(), t.equalsASCII("assistant") else { return nil }
                sawType = true
            } else if k.equalsASCII("timestamp") {
                tsSpan = p.readOptRawSpan()
            } else if k.equalsASCII("requestId") {
                reqId = p.readOptString(scratch: &scratch)
            } else if k.equalsASCII("message") {
                if p.peekByte() == 0x7B && p.enterObject() {
                    hasMsg = true
                    while let mk = p.nextKey() {
                        if mk.equalsASCII("id") {
                            msgId = p.readOptString(scratch: &scratch)
                        } else if mk.equalsASCII("model") {
                            model = p.readOptString(scratch: &scratch)
                        } else if mk.equalsASCII("usage") {
                            if p.peekByte() == 0x7B, let u = parseClaudeUsage(&p, scratch: &scratch) {
                                usageAgg = u.0
                                subParts = u.1
                                hasUsage = true
                            } else {
                                _ = p.skipValue()
                            }
                        } else {
                            _ = p.skipValue()
                        }
                    }
                } else {
                    _ = p.skipValue()
                }
            } else {
                _ = p.skipValue()
            }
        }

        guard sawType, hasMsg, hasUsage, let ts = tsSpan, let secs = parseISO8601Seconds(ts) else { return nil }
        let mainModel = model ?? "unknown"
        if mainModel == "<synthetic>" { return nil }
        let hour = secs / 3600

        let isBedrock = msgId?.hasPrefix("msg_bdrk_") == true
        let mainName = isBedrock ? Self.bedrockPrefix + mainModel : mainModel

        let parts: [(model: String, agg: Agg)]
        if subParts.isEmpty {
            parts = [(mainName, usageAgg)]
        } else {
            var map: [String: Agg] = [mainName: usageAgg]
            // Sub-calls made inside a turn (e.g. the advisor) are listed as extra iterations with their own
            // model; the top-level usage only covers the main model's iterations.
            for sp in subParts where sp.model != mainModel {
                let name = isBedrock ? Self.bedrockPrefix + sp.model : sp.model
                map[name, default: Agg(calls: 0)].add(sp.agg)
            }
            parts = map.map { ($0.key, $0.value) }
        }

        // Bedrock and Cowork transcripts often omit the request id; the message id alone is still unique.
        if let id = msgId {
            return ClaudeRecord(hasId: true, key: id + ":" + (reqId ?? ""), hour: hour, parts: parts)
        }
        return ClaudeRecord(hasId: false, key: "", hour: hour, parts: parts)
    }

    private static func parseClaudeUsage(_ p: inout JSONPull, scratch: inout [UInt8]) -> (Agg, [(model: String, agg: Agg)])? {
        guard p.enterObject() else { return nil }
        var input = 0, output = 0, cacheRead = 0, created = 0
        var hasCC = false, c1h = 0, c5m = 0
        var subParts: [(model: String, agg: Agg)] = []

        while let k = p.nextKey() {
            if k.equalsASCII("input_tokens") {
                input = p.readIntOrSkip()
            } else if k.equalsASCII("output_tokens") {
                output = p.readIntOrSkip()
            } else if k.equalsASCII("cache_read_input_tokens") {
                cacheRead = p.readIntOrSkip()
            } else if k.equalsASCII("cache_creation_input_tokens") {
                created = p.readIntOrSkip()
            } else if k.equalsASCII("cache_creation") {
                if p.peekByte() == 0x7B && p.enterObject() {
                    hasCC = true
                    while let ck = p.nextKey() {
                        if ck.equalsASCII("ephemeral_1h_input_tokens") { c1h = p.readIntOrSkip() }
                        else if ck.equalsASCII("ephemeral_5m_input_tokens") { c5m = p.readIntOrSkip() }
                        else { _ = p.skipValue() }
                    }
                } else {
                    _ = p.skipValue()
                }
            } else if k.equalsASCII("iterations") {
                if p.peekByte() == 0x5B && p.enterArray() {
                    while p.hasNextElem() {
                        if p.peekByte() == 0x7B && p.enterObject() {
                            var itModel: String?
                            var isMessageType = false
                            var itIn = 0, itOut = 0, itCR = 0, itCreated = 0
                            var itHasCC = false, it1h = 0, it5m = 0
                            while let fk = p.nextKey() {
                                if fk.equalsASCII("model") {
                                    itModel = p.readOptString(scratch: &scratch)
                                } else if fk.equalsASCII("type") {
                                    if let t = p.readOptRawSpan() { isMessageType = t.equalsASCII("message") }
                                } else if fk.equalsASCII("input_tokens") { itIn = p.readIntOrSkip() }
                                else if fk.equalsASCII("output_tokens") { itOut = p.readIntOrSkip() }
                                else if fk.equalsASCII("cache_read_input_tokens") { itCR = p.readIntOrSkip() }
                                else if fk.equalsASCII("cache_creation_input_tokens") { itCreated = p.readIntOrSkip() }
                                else if fk.equalsASCII("cache_creation") {
                                    if p.peekByte() == 0x7B && p.enterObject() {
                                        itHasCC = true
                                        while let ck2 = p.nextKey() {
                                            if ck2.equalsASCII("ephemeral_1h_input_tokens") { it1h = p.readIntOrSkip() }
                                            else if ck2.equalsASCII("ephemeral_5m_input_tokens") { it5m = p.readIntOrSkip() }
                                            else { _ = p.skipValue() }
                                        }
                                    } else {
                                        _ = p.skipValue()
                                    }
                                } else {
                                    _ = p.skipValue()
                                }
                            }
                            if let m = itModel, !isMessageType {
                                let okCC = itHasCC && (it1h + it5m == itCreated)
                                subParts.append((m, Agg(input: itIn, output: itOut,
                                                        cacheWrite5m: okCC ? it5m : itCreated,
                                                        cacheWrite1h: okCC ? it1h : 0,
                                                        cacheRead: itCR, calls: 1)))
                            }
                        } else {
                            _ = p.skipValue()
                        }
                    }
                } else {
                    _ = p.skipValue()
                }
            } else {
                _ = p.skipValue()
            }
        }

        // Fall back to the flat total when the breakdown does not add up.
        let okCC = hasCC && (c1h + c5m == created)
        let agg = Agg(input: input, output: output,
                      cacheWrite5m: okCC ? c5m : created,
                      cacheWrite1h: okCC ? c1h : 0,
                      cacheRead: cacheRead, calls: 1)
        return (agg, subParts)
    }

    private func foldClaudeRecord(_ rec: ClaudeRecord) {
        if !rec.hasId {
            for (m, a) in rec.parts { state.hours[rec.hour, default: [:]][m, default: Agg()].add(a) }
            changeCounter += 1
            return
        }
        if var old = state.seen[rec.key] {
            // Streaming logs the same message several times with growing counts; count only the growth.
            for (m, a) in rec.parts {
                let prev = old.parts[m] ?? Agg(calls: 0)
                let delta = a.growth(from: prev)
                guard delta.total > 0 else { continue }
                state.hours[old.hour, default: [:]][m, default: Agg()].add(delta)
                old.parts[m] = a.maxed(with: prev)
                changeCounter += 1
            }
            state.seen[rec.key] = old
        } else {
            var partsMap: [String: Agg] = [:]
            partsMap.reserveCapacity(rec.parts.count)
            for (m, a) in rec.parts {
                state.hours[rec.hour, default: [:]][m, default: Agg()].add(a)
                partsMap[m] = a
            }
            state.seen[rec.key] = Seen(hour: rec.hour, parts: partsMap)
            changeCounter += 1
        }
    }

    /// Claude subscription/API turns, or only the ones Claude Code sent through Bedrock.
    private func claudeHours(bedrock: Bool) -> [Int: [String: Agg]] {
        var out: [Int: [String: Agg]] = [:]
        for (h, byModel) in state.hours {
            let picked = byModel.filter { $0.key.hasPrefix(Self.bedrockPrefix) == bedrock }
            if !picked.isEmpty { out[h] = picked }
        }
        return out
    }

    // MARK: Grok

    /// Full: every session, and forgets removed ones. Otherwise only the hot usage files plus sessions that
    /// appeared in project folders touched in the last two hours.
    private func scanGrok(full: Bool) {
        let root = homeDir.appendingPathComponent(".grok/sessions")
        let fm = FileManager.default
        let hotCutoff = Date().addingTimeInterval(-2 * 3600)
        func mtime(_ url: URL) -> Date? {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        guard let projects = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        var paths: [String] = []
        for p in projects {
            let dir = root.appendingPathComponent(p)
            // A folder's date moves when an entry is added, so untouched projects and sessions are skipped.
            guard full || (mtime(dir) ?? .distantPast) >= hotCutoff,
                  let sessions = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for s in sessions {
                let session = dir.appendingPathComponent(s)
                let path = session.appendingPathComponent("usage.json").path
                if full {
                    paths.append(path)
                } else if !grokHot.contains(path), (mtime(session) ?? .distantPast) >= hotCutoff {
                    grokHot.insert(path) // usage.json may not exist yet; it is picked up once it does
                }
            }
        }
        if full { grokHot = [] } else { paths = Array(grokHot) }
        var present = Set<String>()
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard let mtime = mtime(url) else { continue }
            present.insert(path)
            if mtime >= hotCutoff { grokHot.insert(path) }
            lastActivity = max(lastActivity, mtime)
            if grokFiles[path]?.mtime == mtime { continue }
            grokFiles[path] = GrokFile(mtime: mtime, turns: parseGrokUsage(url))
            changeCounter += 1
            dirty = true
        }
        if full { grokFiles = grokFiles.filter { present.contains($0.key) } }
    }

    private func parseGrokUsage(_ url: URL) -> [GrokTurn] {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let turns = json["turns"] as? [[String: Any]] else { return [] }
        return turns.compactMap { t in
            guard let ended = t.string("endedAt"), let date = ISO.parse(ended) else { return nil }
            let cached = t.int("cachedReadTokens")
            let agg = Agg(input: max(t.int("inputTokens") - cached, 0), output: t.int("outputTokens"),
                          cacheWrite5m: t.int("cacheCreationTokens"), cacheRead: cached,
                          calls: t.int("modelCalls"), costTicks: t.int("costUsdTicks"))
            // Resumed and forked sessions repeat inherited turns, so dedupe on content.
            let key = "\(ended)|\(t.int("totalTokens"))|\(t.int("costUsdTicks"))"
            return GrokTurn(key: key, hour: Int(date.timeIntervalSince1970 / 3600),
                            model: t.string("primaryModelId") ?? "grok", agg: agg)
        }
    }

    private func grokHours() -> [Int: [String: Agg]] {
        var seen = Set<String>()
        var hours: [Int: [String: Agg]] = [:]
        for f in grokFiles.values {
            for t in f.turns where seen.insert(t.key).inserted {
                hours[t.hour, default: [:]][t.model, default: Agg()].add(t.agg)
            }
        }
        return hours
    }

    // MARK: Codex

    /// Codex (CLI and the ChatGPT desktop app) writes one rollout per thread under ~/.codex/sessions/YYYY/MM/DD,
    /// moved to archived_sessions when archived. Rollouts are appended to, so only new bytes are read.
    private func scanCodex(full: Bool) {
        let r = Self.scanCodex(root: homeDir.appendingPathComponent(".codex"), full: full, files: &codexFiles, hot: &codexHot)
        lastActivity = max(lastActivity, r.newest)
        if r.changed > 0 { changeCounter += r.changed; dirty = true }
    }

    /// One pass over `root` (~/.codex). Full: walks everything, rebuilds `hot` (modified in the last two hours)
    /// and forgets removed or aged-out files. Otherwise only re-stats `hot` and lists the day folders of today
    /// and yesterday for new rollouts. Returns how many files had new bytes and the newest write seen.
    static func scanCodex(root: URL, full: Bool, now: Date = Date(), files: inout [String: CodexFile],
                          hot: inout Set<String>) -> (changed: Int, newest: Date) {
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86400)
        let hotCutoff = now.addingTimeInterval(-2 * 3600)
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let fm = FileManager.default
        var present = Set<String>()
        var changed = 0
        var newest = Date.distantPast
        var toScan: [(path: String, file: CodexFile)] = []
        func collect(_ url: URL) {
            guard let v = try? url.resourceValues(forKeys: Set(keys)), let mtime = v.contentModificationDate,
                  mtime >= cutoff else { return }
            present.insert(url.path)
            if mtime >= hotCutoff { hot.insert(url.path) }
            newest = max(newest, mtime)
            let size = UInt64(v.fileSize ?? 0)
            var f = files[url.path] ?? CodexFile()
            if f.offset == size { return }
            if size < f.offset { f = CodexFile() } // rewritten; dedupe keys prevent double counting
            toScan.append((url.path, f))
        }
        if full {
            hot = []
            for dir in ["sessions", "archived_sessions"] {
                guard let en = fm.enumerator(at: root.appendingPathComponent(dir), includingPropertiesForKeys: keys) else { continue }
                for case let url as URL in en where url.pathExtension == "jsonl" { collect(url) }
            }
            files = files.filter { present.contains($0.key) }
        } else {
            for path in hot { collect(URL(fileURLWithPath: path)) }
            // Codex names the day folder by local date; UTC is covered too in case that ever differs.
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyy/MM/dd"
            var days = Set<String>()
            for zone in [TimeZone.current, TimeZone(secondsFromGMT: 0)!] {
                fmt.timeZone = zone
                for d in [now, now.addingTimeInterval(-86400)] { days.insert(fmt.string(from: d)) }
            }
            for day in days {
                let items = (try? fm.contentsOfDirectory(at: root.appendingPathComponent("sessions/\(day)"),
                                                         includingPropertiesForKeys: keys)) ?? []
                for url in items where url.pathExtension == "jsonl" && !hot.contains(url.path) { collect(url) }
            }
        }
        if !toScan.isEmpty {
            let scanned = parMapDynamic(toScan, chunkSize: 1) { item -> (String, CodexFile) in
                var f = item.file
                f.offset = parseCodexRollout(item.path, from: f.offset, model: &f.model, into: &f.turns)
                return (item.path, f)
            }
            for (path, f) in scanned {
                files[path] = f
                changed += 1
            }
        }
        return (changed, newest)
    }

    /// Appends one turn per `token_usage_record` found from `offset`; the model comes from the preceding
    /// `turn_context`, carried in `model` across calls. Returns the new offset.
    /// `input_tokens` includes the cached part and `output_tokens` the reasoning part, as in the OpenAI API.
    static func parseCodexRollout(_ path: String, from offset: UInt64 = 0, model: inout String,
                                  into turns: inout [CodexTurn]) -> UInt64 {
        var scratch: [UInt8] = []
        return scanMappedLines(path, from: offset) { base, len in
            // Cheap SIMD prefilter; most lines are messages and tool output.
            guard codexNeedle1.contained(in: base, count: len) || codexNeedle2.contained(in: base, count: len) else { return }
            var p = JSONPull(base, count: len)
            guard p.enterObject() else { return }
            var kind = 0 // 1 = turn_context, 2 = token_usage_record
            var tsSpan: ByteSpan?
            var hasPayload = false
            var ctxModel: String?
            var respId: String?
            var hasUsage = false
            var inTok = 0, cached = 0, cwrite = 0, outTok = 0, totalTok = 0

            while let k = p.nextKey() {
                if k.equalsASCII("type") {
                    guard let t = p.readOptRawSpan() else { return }
                    if t.equalsASCII("turn_context") { kind = 1 }
                    else if t.equalsASCII("token_usage_record") { kind = 2 }
                    else { return }
                } else if k.equalsASCII("timestamp") {
                    tsSpan = p.readOptRawSpan()
                } else if k.equalsASCII("payload") {
                    if p.peekByte() == 0x7B && p.enterObject() {
                        hasPayload = true
                        while let pk = p.nextKey() {
                            if pk.equalsASCII("model") {
                                ctxModel = p.readOptString(scratch: &scratch)
                            } else if pk.equalsASCII("response_id") {
                                respId = p.readOptString(scratch: &scratch)
                            } else if pk.equalsASCII("usage") {
                                if p.peekByte() == 0x7B && p.enterObject() {
                                    hasUsage = true
                                    while let uk = p.nextKey() {
                                        if uk.equalsASCII("input_tokens") { inTok = p.readIntOrSkip() }
                                        else if uk.equalsASCII("cached_input_tokens") { cached = p.readIntOrSkip() }
                                        else if uk.equalsASCII("cache_write_input_tokens") { cwrite = p.readIntOrSkip() }
                                        else if uk.equalsASCII("output_tokens") { outTok = p.readIntOrSkip() }
                                        else if uk.equalsASCII("total_tokens") { totalTok = p.readIntOrSkip() }
                                        else { _ = p.skipValue() }
                                    }
                                } else { _ = p.skipValue() }
                            } else {
                                _ = p.skipValue()
                            }
                        }
                    } else { _ = p.skipValue() }
                } else {
                    _ = p.skipValue()
                }
            }

            guard hasPayload else { return }
            if kind == 1 {
                if let m = ctxModel { model = m }
                return
            }
            guard kind == 2, hasUsage, let ts = tsSpan, let secs = parseISO8601Seconds(ts) else { return }
            let agg = Agg(input: max(inTok - cached - cwrite, 0), output: outTok,
                          cacheWrite5m: cwrite, cacheRead: cached, calls: 1)
            // Forked threads copy their parent's records, so dedupe on the response id.
            let key = respId ?? "\(ts.makeString())|\(totalTok)"
            turns.append(CodexTurn(key: key, hour: secs / 3600, model: model, agg: agg))
        }
    }

    private func codexHours() -> [Int: [String: Agg]] { Self.bucket(codexFiles.values.flatMap(\.turns)) }

    // MARK: Antigravity

    /// Antigravity writes one append-only transcript per conversation under
    /// ~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript.jsonl (and ~/.gemini/antigravity/brain).
    private func scanAntigravity(full: Bool) {
        let roots = [
            homeDir.appendingPathComponent(".gemini/antigravity-cli/brain"),
            homeDir.appendingPathComponent(".gemini/antigravity/brain"),
        ]
        let r = Self.scanAntigravity(roots: roots, full: full, files: &antigravityFiles, hot: &antigravityHot)
        lastActivity = max(lastActivity, r.newest)
        if r.changed > 0 { changeCounter += r.changed; dirty = true }
    }

    static func scanAntigravity(roots: [URL], full: Bool, now: Date = Date(), files: inout [String: CodexFile],
                                hot: inout Set<String>) -> (changed: Int, newest: Date) {
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86400)
        let hotCutoff = now.addingTimeInterval(-2 * 3600)
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let fm = FileManager.default
        var present = Set<String>()
        var changed = 0
        var newest = Date.distantPast
        var toScan: [(path: String, convId: String, file: CodexFile)] = []
        func collect(_ url: URL, conversationId: String) {
            guard let v = try? url.resourceValues(forKeys: Set(keys)), let mtime = v.contentModificationDate,
                  mtime >= cutoff else { return }
            present.insert(url.path)
            if mtime >= hotCutoff { hot.insert(url.path) }
            newest = max(newest, mtime)
            let size = UInt64(v.fileSize ?? 0)
            var f = files[url.path] ?? CodexFile(offset: 0, model: "gemini", turns: [])
            if f.offset == size { return }
            if size < f.offset { f = CodexFile(offset: 0, model: "gemini", turns: []) }
            toScan.append((url.path, conversationId, f))
        }
        if full {
            hot = []
            for root in roots {
                guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { continue }
                for dir in dirs {
                    let transcript = dir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                    collect(transcript, conversationId: dir.lastPathComponent)
                }
            }
            files = files.filter { present.contains($0.key) }
        } else {
            for path in hot {
                let url = URL(fileURLWithPath: path)
                let convId = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                collect(url, conversationId: convId)
            }
            // Cheap new-conversation discovery: only check brain folders modified in the last two hours.
            for root in roots {
                guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
                for dir in dirs {
                    let mtime = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                    guard mtime >= hotCutoff else { continue }
                    let transcript = dir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                    if !hot.contains(transcript.path) { collect(transcript, conversationId: dir.lastPathComponent) }
                }
            }
        }
        if !toScan.isEmpty {
            let scanned = parMapDynamic(toScan, chunkSize: 4) { item -> (String, CodexFile) in
                var f = item.file
                f.offset = parseAntigravityTranscript(item.path, from: f.offset, conversationId: item.convId,
                                                      model: &f.model, into: &f.turns)
                return (item.path, f)
            }
            for (path, f) in scanned {
                files[path] = f
                changed += 1
            }
        }
        return (changed, newest)
    }

    /// Strips Antigravity reasoning-effort suffixes (`-xhigh`, `-high`, `-tiered-high`, etc.) so efforts
    /// roll up under their base model id and match LiteLLM pricing keys.
    static func normalizeAntigravityModel(_ model: String) -> String {
        var s = model
        for suffix in ["-xhigh", "-medium", "-none", "-high", "-low", "-max"] where s.hasSuffix(suffix) {
            s.removeLast(suffix.count)
            if s.hasSuffix("-tiered") { s.removeLast(7) }
            return s
        }
        return model
    }

    /// Appends one turn per PLANNER_RESPONSE or CHECKPOINT step with tokens from `offset`.
    /// `input_tokens` and `cache_read_tokens` are disjoint in Antigravity transcripts; CHECKPOINT steps
    /// omit `model` and inherit the conversation's last model.
    static func parseAntigravityTranscript(_ path: String, from offset: UInt64 = 0, conversationId: String,
                                           model: inout String, into turns: inout [CodexTurn]) -> UInt64 {
        var scratch: [UInt8] = []
        return scanMappedLines(path, from: offset) { base, len in
            guard antigravityNeedle.contained(in: base, count: len) else { return }
            var p = JSONPull(base, count: len)
            guard p.enterObject() else { return }
            var validType = false
            var tsSpan: ByteSpan?
            var lineModel: String?
            var stepIdx = 0, inTok = 0, outTok = 0, cwTok = 0, crTok = 0

            while let k = p.nextKey() {
                if k.equalsASCII("type") {
                    guard let t = p.readOptRawSpan(),
                          t.equalsASCII("PLANNER_RESPONSE") || t.equalsASCII("CHECKPOINT") else { return }
                    validType = true
                } else if k.equalsASCII("created_at") {
                    tsSpan = p.readOptRawSpan()
                } else if k.equalsASCII("model") {
                    lineModel = p.readOptString(scratch: &scratch)
                } else if k.equalsASCII("step_index") { stepIdx = p.readIntOrSkip() }
                else if k.equalsASCII("input_tokens") { inTok = p.readIntOrSkip() }
                else if k.equalsASCII("output_tokens") { outTok = p.readIntOrSkip() }
                else if k.equalsASCII("cache_write_tokens") { cwTok = p.readIntOrSkip() }
                else if k.equalsASCII("cache_read_tokens") { crTok = p.readIntOrSkip() }
                else { _ = p.skipValue() }
            }

            guard validType, let ts = tsSpan, let secs = parseISO8601Seconds(ts) else { return }
            if let raw = lineModel, !raw.isEmpty { model = normalizeAntigravityModel(raw) }
            let agg = Agg(input: inTok, output: outTok, cacheWrite5m: cwTok, cacheRead: crTok, calls: 1)
            guard agg.total > 0 else { return }
            let key = "\(conversationId):\(stepIdx)"
            turns.append(CodexTurn(key: key, hour: secs / 3600, model: model, agg: agg))
        }
    }

    private func antigravityHours() -> [Int: [String: Agg]] { Self.bucket(antigravityFiles.values.flatMap(\.turns)) }

    /// Hour and model buckets from turns, counting each key once (forked or resumed sessions repeat turns).
    static func bucket(_ turns: some Sequence<CodexTurn>) -> [Int: [String: Agg]] {
        var seen = Set<String>()
        var hours: [Int: [String: Agg]] = [:]
        for t in turns where seen.insert(t.key).inserted {
            hours[t.hour, default: [:]][t.model, default: Agg()].add(t.agg)
        }
        return hours
    }

    // MARK: OpenCode

    /// OpenCode keeps every turn in SQLite (`session_message`, one row per message id, so no dedupe is needed).
    /// Only rows written since the last scan are read; a row carries the whole message, up to hundreds of MB.
    private func scanOpenCode() {
        let db = homeDir.appendingPathComponent(".local/share/opencode/opencode.db").path
        // Writes land in the WAL first, so its mtime is the one that moves.
        let stamp = [db, db + "-wal"].compactMap {
            (try? FileManager.default.attributesOfItem(atPath: $0))?[.modificationDate] as? Date
        }.max() ?? .distantPast
        guard stamp != opencodeStamp else { return }
        let cutoff = Int64(Date().addingTimeInterval(-Double(Self.retentionDays) * 86400).timeIntervalSince1970 * 1000)
        guard let rows = Self.queryOpenCode(db, since: cutoff, updatedAfter: opencodeUpdated) else { return }
        opencodeStamp = stamp
        for t in rows.turns { opencodeTurns[t.key] = t }
        opencodeTurns = opencodeTurns.filter { $0.value.hour >= Int(cutoff / 3_600_000) }
        opencodeHours = Self.bucket(opencodeTurns.values)
        if rows.updated > 0 {
            opencodeUpdated = max(opencodeUpdated, rows.updated)
            lastActivity = max(lastActivity, Date(timeIntervalSince1970: Double(rows.updated) / 1000))
        }
        changeCounter += 1
        dirty = true
    }

    /// Assistant messages created since `since` and updated at or after `updatedAfter` (both ms), keyed by id,
    /// plus the newest time_updated seen. nil when the database is missing or its layout changed
    /// (OpenCode has renamed tables before).
    static func queryOpenCode(_ path: String, since: Int64, updatedAfter: Int64 = 0) -> (turns: [CodexTurn], updated: Int64)? {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(handle, 500)
        // json_extract would parse the whole row (gigabytes of memory for a 300 MB message) and even substr loads
        // it whole, so the head (model) and the tail (tokens, the last key OpenCode writes) are read as blob ranges.
        let sql = """
            SELECT rowid, id, time_created, time_updated
            FROM session_message
            WHERE type = 'assistant' AND time_created >= ? AND time_updated >= ?
            """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_int64(stmt, 1, since)
        sqlite3_bind_int64(stmt, 2, updatedAfter)
        var turns: [CodexTurn] = []
        var updated: Int64 = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            updated = max(updated, sqlite3_column_int64(stmt, 3))
            var blob: OpaquePointer?
            guard sqlite3_blob_open(handle, "main", "session_message", "data", sqlite3_column_int64(stmt, 0), 0, &blob) == SQLITE_OK
            else { continue }
            defer { sqlite3_blob_close(blob) }
            let size = Int(sqlite3_blob_bytes(blob))
            func read(_ from: Int, _ count: Int) -> String {
                var buf = [UInt8](repeating: 0, count: count)
                guard sqlite3_blob_read(blob, &buf, Int32(count), Int32(from)) == SQLITE_OK else { return "" }
                return String(decoding: buf, as: UTF8.self)
            }
            guard let tokens = jsonObject(after: "\"tokens\":", in: read(max(size - 1024, 0), min(1024, size)), backwards: true)
            else { continue }
            let cache = tokens.dict("cache") ?? [:]
            let id = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            turns.append(CodexTurn(key: id, hour: Int(sqlite3_column_int64(stmt, 2) / 3_600_000),
                                   model: jsonObject(after: "\"model\":", in: read(0, min(512, size)))?.string("id") ?? "opencode",
                                   agg: Agg(input: tokens.int("input"), output: tokens.int("output") + tokens.int("reasoning"),
                                            cacheWrite5m: cache.int("write"), cacheRead: cache.int("read"), calls: 1)))
        }
        return (turns, updated)
    }

    /// The `{...}` object that follows `key` in a fragment of a larger JSON document.
    static func jsonObject(after key: String, in fragment: String, backwards: Bool = false) -> [String: Any]? {
        guard let r = fragment.range(of: key, options: backwards ? .backwards : []), fragment[r.upperBound...].first == "{"
        else { return nil }
        var depth = 0
        // shortcut: braces inside string values are not skipped, which the model and tokens objects never contain.
        for i in fragment[r.upperBound...].indices {
            if fragment[i] == "{" { depth += 1 }
            if fragment[i] == "}" { depth -= 1 }
            if depth == 0 { return try? JSONSerialization.jsonObject(with: Data(fragment[r.upperBound...i].utf8)) as? [String: Any] }
        }
        return nil
    }

    // MARK: Summaries

    /// Calendar-day windows like ccusage: today, the last 7 days and the last 30 days, all including today.
    static func summarize(_ hours: [Int: [String: Agg]], windowStart: Date?) -> UsageSummary {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let weekStart = cal.date(byAdding: .day, value: -6, to: today)!
        let monthStart = cal.date(byAdding: .day, value: -29, to: today)!
        let windowHour = windowStart.map { Int($0.timeIntervalSince1970 / 3600) }

        var s = UsageSummary(monthStart: monthStart)
        if windowHour != nil { s.window = Totals() }
        var bars: [String: DayBar] = [:]
        var models: [String: (Int, Double?)] = [:]

        for (hour, byModel) in hours {
            let date = Date(timeIntervalSince1970: Double(hour) * 3600)
            guard date >= monthStart else { continue }
            let day = cal.startOfDay(for: date)
            for (model, a) in byModel {
                let cost = Pricing.shared.cost(model: model, a)
                let c = cost ?? 0
                let t = a.total
                s.month.tokens += t; s.month.cost += c
                if date >= weekStart { s.week.tokens += t; s.week.cost += c }
                if date >= today { s.today.tokens += t; s.today.cost += c }
                if let wh = windowHour, hour >= wh { s.window!.tokens += t; s.window!.cost += c }

                let family = modelFamily(model)
                let key = "\(day.timeIntervalSince1970)-\(family)"
                var bar = bars[key] ?? DayBar(day: day, family: family, tokens: 0, cost: 0)
                bar.tokens += t; bar.cost += c
                bars[key] = bar

                var m = models[model] ?? (0, 0)
                m.0 += t
                m.1 = (m.1 != nil && cost != nil) ? m.1! + cost! : nil
                models[model] = m
            }
        }
        s.bars = bars.values.sorted { ($0.day, $0.family) < ($1.day, $1.family) }
        s.models = models.map { ModelRow(model: $0.key, tokens: $0.value.0, cost: $0.value.1) }
            .sorted { $0.tokens > $1.tokens }
        return s
    }

    // MARK: Cache

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheFile),
              let s = try? JSONDecoder().decode(State.self, from: data), s.version == State().version else { return }
        state = s
        grokFiles = s.grok ?? [:]
        codexFiles = s.codex ?? [:]
        antigravityFiles = s.antigravity ?? [:]
        opencodeTurns = s.opencode ?? [:]
        opencodeUpdated = s.opencodeUpdated ?? 0
        opencodeHours = Self.bucket(opencodeTurns.values)
    }

    private func saveCache() {
        state.grok = grokFiles
        state.codex = codexFiles
        state.antigravity = antigravityFiles
        state.opencode = opencodeTurns
        state.opencodeUpdated = opencodeUpdated
        let data = Self.encodeStateJSON(state)
        try? data.write(to: cacheFile, options: .atomic)
        dirty = false
        lastSave = Date()
    }

    /// Streams `State` into the exact `Codable`-compatible `claude-ledger.json` schema without reflection overhead.
    static func encodeStateJSON(_ s: State) -> Data {
        var w = FastJSONWriter(capacity: 256 * 1024)

        @inline(__always)
        func writeAgg(_ a: Agg) {
            w.writeASCII("{\"input\":"); w.writeInt(a.input)
            w.writeASCII(",\"output\":"); w.writeInt(a.output)
            w.writeASCII(",\"cacheWrite5m\":"); w.writeInt(a.cacheWrite5m)
            w.writeASCII(",\"cacheWrite1h\":"); w.writeInt(a.cacheWrite1h)
            w.writeASCII(",\"cacheRead\":"); w.writeInt(a.cacheRead)
            w.writeASCII(",\"calls\":"); w.writeInt(a.calls)
            if let ticks = a.costTicks {
                w.writeASCII(",\"costTicks\":"); w.writeInt(ticks)
            }
            w.writeByte(0x7D)
        }

        @inline(__always)
        func writeCodexTurn(_ t: CodexTurn) {
            w.writeASCII("{\"key\":"); w.writeString(t.key)
            w.writeASCII(",\"hour\":"); w.writeInt(t.hour)
            w.writeASCII(",\"model\":"); w.writeString(t.model)
            w.writeASCII(",\"agg\":"); writeAgg(t.agg)
            w.writeByte(0x7D)
        }

        func writeCodexFiles(_ map: [String: CodexFile]) {
            w.writeByte(0x7B)
            var first = true
            for (path, f) in map {
                if !first { w.writeByte(0x2C) }; first = false
                w.writeString(path)
                w.writeASCII(":{\"offset\":"); w.writeUInt64(f.offset)
                w.writeASCII(",\"model\":"); w.writeString(f.model)
                w.writeASCII(",\"turns\":[")
                var firstT = true
                for t in f.turns {
                    if !firstT { w.writeByte(0x2C) }; firstT = false
                    writeCodexTurn(t)
                }
                w.writeASCII("]}")
            }
            w.writeByte(0x7D)
        }

        w.writeASCII("{\"version\":"); w.writeInt(s.version)

        w.writeASCII(",\"files\":{")
        var first = true
        for (path, mark) in s.files {
            if !first { w.writeByte(0x2C) }; first = false
            w.writeString(path); w.writeASCII(":{\"offset\":"); w.writeUInt64(mark.offset); w.writeByte(0x7D)
        }

        w.writeASCII("},\"seen\":{")
        first = true
        for (key, seen) in s.seen {
            if !first { w.writeByte(0x2C) }; first = false
            w.writeString(key); w.writeASCII(":{\"hour\":"); w.writeInt(seen.hour); w.writeASCII(",\"parts\":{")
            var firstP = true
            for (m, a) in seen.parts {
                if !firstP { w.writeByte(0x2C) }; firstP = false
                w.writeString(m); w.writeByte(0x3A); writeAgg(a)
            }
            w.writeASCII("}}")
        }

        w.writeASCII("},\"hours\":{")
        first = true
        for (h, byModel) in s.hours {
            if !first { w.writeByte(0x2C) }; first = false
            w.writeByte(0x22); w.writeInt(h); w.writeASCII("\":{")
            var firstM = true
            for (m, a) in byModel {
                if !firstM { w.writeByte(0x2C) }; firstM = false
                w.writeString(m); w.writeByte(0x3A); writeAgg(a)
            }
            w.writeByte(0x7D)
        }
        w.writeByte(0x7D)

        if let grok = s.grok {
            w.writeASCII(",\"grok\":{")
            first = true
            for (path, f) in grok {
                if !first { w.writeByte(0x2C) }; first = false
                w.writeString(path)
                w.writeASCII(":{\"mtime\":"); w.writeDouble(f.mtime.timeIntervalSinceReferenceDate)
                w.writeASCII(",\"turns\":[")
                var firstT = true
                for t in f.turns {
                    if !firstT { w.writeByte(0x2C) }; firstT = false
                    w.writeASCII("{\"key\":"); w.writeString(t.key)
                    w.writeASCII(",\"hour\":"); w.writeInt(t.hour)
                    w.writeASCII(",\"model\":"); w.writeString(t.model)
                    w.writeASCII(",\"agg\":"); writeAgg(t.agg)
                    w.writeByte(0x7D)
                }
                w.writeASCII("]}")
            }
            w.writeByte(0x7D)
        }

        if let codex = s.codex {
            w.writeASCII(",\"codex\":"); writeCodexFiles(codex)
        }
        if let opencode = s.opencode {
            w.writeASCII(",\"opencode\":{")
            first = true
            for (id, t) in opencode {
                if !first { w.writeByte(0x2C) }; first = false
                w.writeString(id); w.writeByte(0x3A); writeCodexTurn(t)
            }
            w.writeByte(0x7D)
        }
        if let updated = s.opencodeUpdated {
            w.writeASCII(",\"opencodeUpdated\":"); w.writeInt64(updated)
        }
        if let antigravity = s.antigravity {
            w.writeASCII(",\"antigravity\":"); writeCodexFiles(antigravity)
        }
        w.writeByte(0x7D)
        return Data(w.buf)
    }
}
