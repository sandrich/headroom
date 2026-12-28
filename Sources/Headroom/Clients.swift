import Foundation
import CryptoKit

// MARK: - Claude plan limits

struct LimitEntry: Identifiable {
    var id: String
    var name: String
    var percent: Double
    var resetsAt: Date?
    /// Length of the window, used to draw the pace marker.
    var window: TimeInterval?
    var note: String?
}

struct ClaudeLimits {
    var session: LimitEntry?
    var weekly: LimitEntry?
    var model: LimitEntry?
    var all: [LimitEntry]
    var plan: String?
    /// Extra usage credits bought on top of the plan, nil when the account has no spend limit.
    var spend: LimitEntry?
    var fetchedAt: Date
    /// Label of an extra Claude Code login, nil for the default one.
    var account: String?
}

/// Groups the same limit across accounts by name, in first-seen order, so each row draws one bar per account.
func limitRows(_ accounts: [ClaudeLimits]) -> [[(account: Int, entry: LimitEntry)]] {
    var rows: [[(account: Int, entry: LimitEntry)]] = []
    for (a, l) in accounts.enumerated() {
        for e in l.all {
            if let i = rows.firstIndex(where: { $0[0].entry.name == e.name }) { rows[i].append((a, e)) } else { rows.append([(a, e)]) }
        }
    }
    return rows
}

enum ClientError: LocalizedError {
    case notLoggedIn(String)
    /// The tool is not installed or has no account; the UI hides that provider.
    case notConfigured
    case http(Int)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .notLoggedIn(let m): return m
        case .notConfigured: return "Not set up"
        case .http(401): return "Token expired, will retry"
        case .http(429): return "Rate limited, backing off"
        case .http(let c): return "HTTP \(c)"
        case .badResponse: return "Unexpected response"
        }
    }
}

private let session: URLSession = {
    let c = URLSessionConfiguration.ephemeral
    c.timeoutIntervalForRequest = 15
    c.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: c)
}()

private func getJSON(_ url: URL, headers: [String: String]) async throws -> [String: Any] {
    var req = URLRequest(url: url)
    headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
    let (data, resp) = try await session.data(for: req)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard code == 200 else { throw ClientError.http(code) }
    guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ClientError.badResponse }
    return json
}

/// Reads plan limits with the OAuth token Claude Code keeps in the login keychain.
/// The token is never refreshed or stored here; Claude Code owns its rotation.
final class ClaudeLimitsClient {
    private struct Creds { var token: String; var expiresAt: Date?; var plan: String? }

    private let service: String
    let account: String?

    init(service: String = "Claude Code-credentials", account: String? = nil) {
        self.service = service
        self.account = account
    }

    /// Extra logins made with CLAUDE_CONFIG_DIR=~/.claude-<name>, labeled with their organization.
    static func extraAccounts() -> [ClaudeLimitsClient] {
        configDirs().map { dir in
            let json = (try? Data(contentsOf: dir.appendingPathComponent(".claude.json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let name = json?.dict("oauthAccount")?.string("organizationName") ?? String(dir.lastPathComponent.dropFirst(".claude-".count))
            return ClaudeLimitsClient(service: keychainService(dir.path), account: name)
        }
    }

    static func configDirs() -> [URL] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(at: homeDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(".claude-") && fm.fileExists(atPath: $0.appendingPathComponent(".claude.json").path) }
            .sorted { $0.path < $1.path }
    }

    /// Claude Code suffixes the keychain entry of a non-default config folder with the first 8 hex digits of the SHA-256 of its path.
    static func keychainService(_ path: String) -> String {
        "Claude Code-credentials-" + SHA256.hash(data: Data(path.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private func credentials() -> Creds? {
        guard let out = runProcess("/usr/bin/security", ["find-generic-password", "-s", service, "-w"]),
              out.status == 0,
              let json = try? JSONSerialization.jsonObject(with: out.output) as? [String: Any],
              let oauth = json.dict("claudeAiOauth"),
              let token = oauth.string("accessToken") else { return nil }
        let exp = oauth.double("expiresAt").map { Date(timeIntervalSince1970: $0 / 1000) }
        return Creds(token: token, expiresAt: exp, plan: Self.planName(oauth.string("subscriptionType"), oauth.string("rateLimitTier")))
    }

    /// Maps Claude Code's OAuth subscription and rate-limit tier to Anthropic's current plan names
    /// (since Oct 2026: Max 5x -> Max, Max 20x -> Ultra, without multiplier suffixes).
    static func planName(_ sub: String?, _ tier: String?) -> String? {
        if let t = tier?.lowercased() {
            if t.contains("ultra") || t.contains("max_20x") { return "Ultra" }
            if t.contains("max_5x") { return "Max" }
        }
        guard let sub, !sub.isEmpty else { return nil }
        return sub.prefix(1).uppercased() + sub.dropFirst()
    }

    func fetch() async throws -> ClaudeLimits {
        guard let creds = credentials() else { throw ClientError.notConfigured }
        if let exp = creds.expiresAt, exp < Date() { throw ClientError.notLoggedIn("Token expired, run Claude Code to refresh") }

        let json = try await getJSON(URL(string: "https://api.anthropic.com/api/oauth/usage")!, headers: [
            "Authorization": "Bearer \(creds.token)",
            "anthropic-beta": "oauth-2025-04-20",
            "Accept": "application/json",
            "User-Agent": "claude-code/2.1 headroom",
        ])

        return Self.parse(json, plan: creds.plan, account: account)
    }

    static func parse(_ json: [String: Any], plan: String? = nil, account: String? = nil, now: Date = Date()) -> ClaudeLimits {
        var result = ClaudeLimits(all: [], plan: plan, fetchedAt: now, account: account)
        let limits = json["limits"] as? [[String: Any]] ?? []
        let shares = json["weekly_scoped_shares"] as? [[String: Any]] ?? []

        for (i, l) in limits.enumerated() {
            let kind = l.string("kind") ?? "limit"
            let scopeName = l.dict("scope")?.dict("model")?.string("display_name")
                ?? l.dict("scope")?.dict("surface")?.string("display_name")
            var entry = LimitEntry(id: "\(kind)-\(i)", name: kind, percent: l.double("percent") ?? 0,
                                   resetsAt: ISO.parse(l.string("resets_at")))
            switch kind {
            case "session":
                entry.name = "Session (5h)"
                entry.window = 5 * 3600
                result.session = entry
            case "weekly_all":
                entry.name = "Weekly"
                entry.window = 7 * 86400
                result.weekly = entry
            default:
                entry.name = "Weekly " + (scopeName ?? kind.replacingOccurrences(of: "_", with: " "))
                entry.window = kind.hasPrefix("weekly") ? 7 * 86400 : nil
                if let share = shares.first(where: { $0.int("limit_index") == i }),
                   let used = share.double("used_percent_of_weekly"), let allow = share.double("allowance_percent_of_weekly") {
                    entry.note = "\(Int(used))% of weekly used, \(Int(allow))% allowed"
                }
                if result.model == nil || scopeName?.localizedCaseInsensitiveContains("fable") == true {
                    result.model = entry
                }
            }
            result.all.append(entry)
        }

        // Older response shape without the `limits` array. Skip when `limits` is present so plans
        // without a 5h session limit (verified Ultra) do not resurrect a stale legacy `five_hour` field.
        if limits.isEmpty {
            if let fh = json.dict("five_hour"), let pct = fh.double("utilization") {
                let e = LimitEntry(id: "five_hour", name: "Session (5h)", percent: pct,
                                   resetsAt: ISO.parse(fh.string("resets_at")), window: 5 * 3600)
                result.session = e
                result.all.insert(e, at: 0)
            }
            if let sd = json.dict("seven_day"), let pct = sd.double("utilization") {
                let e = LimitEntry(id: "seven_day", name: "Weekly", percent: pct,
                                   resetsAt: ISO.parse(sd.string("resets_at")), window: 7 * 86400)
                result.weekly = e
                result.all.append(e)
            }
        }
        result.spend = parseSpend(json)
        return result
    }

    /// A spend limit normalized to major currency units.
    private struct RawSpend {
        var spent: Double?, limit: Double?, percent: Double?, currency: String?, enabled = true
    }

    /// Extra usage credits, from `spend` (v2) or `extra_usage` (v1). Shown only when there is a limit above zero.
    static func parseSpend(_ json: [String: Any]) -> LimitEntry? {
        let candidates = [json.dict("spend").map(rawSpend), json.dict("extra_usage").map(rawExtraUsage)].compactMap { $0 }
        guard let raw = candidates.first(where: { ($0.limit ?? 0) > 0 && ($0.spent != nil || $0.percent != nil) }),
              let limit = raw.limit,
              let percent = raw.spent.map({ $0 / limit * 100 }) ?? raw.percent else { return nil }
        let code = raw.currency.flatMap { $0.isEmpty ? nil : $0 } ?? "USD"
        func money(_ v: Double) -> String { Fmt.money(v, currency: code) }
        var note = raw.spent.map { "\(money($0)) of \(money(limit))" } ?? "\(money(limit)) limit"
        if !raw.enabled { note += ", turned off" }
        return LimitEntry(id: "spend", name: "Usage credits", percent: min(100, max(0, percent)), note: note)
    }

    /// `spend`: minor-unit money objects `{amount_minor, exponent, currency}`.
    private static func rawSpend(_ s: [String: Any]) -> RawSpend {
        func money(_ key: String) -> (value: Double, currency: String?)? {
            guard let d = s.dict(key), let minor = d.double("amount_minor") else { return nil }
            let exp = max(0, d.double("exponent") ?? 2)
            return (minor / pow(10, exp), d.string("currency")?.trimmingCharacters(in: .whitespaces))
        }
        let used = money("used"), limit = money("limit")
        return RawSpend(spent: used?.value, limit: limit?.value, percent: nil,
                        currency: used?.currency ?? limit?.currency, enabled: s["enabled"] as? Bool ?? true)
    }

    /// `extra_usage`: amounts in cents (minor units).
    private static func rawExtraUsage(_ e: [String: Any]) -> RawSpend {
        RawSpend(spent: e.double("used_credits").map { $0 / 100 }, limit: e.double("monthly_limit").map { $0 / 100 },
                 percent: e.double("utilization"), currency: e.string("currency")?.trimmingCharacters(in: .whitespaces),
                 enabled: e["is_enabled"] as? Bool ?? true)
    }
}

// MARK: - Grok plan usage

struct GrokPlan {
    var percent: Double
    var periodStart: Date?
    var periodEnd: Date?
    var periodName: String
    var products: [(name: String, percent: Double)]
    var fetchedAt: Date
}

/// Reads Grok credit usage with the token the grok CLI stores in ~/.grok/auth.json.
/// When the token has expired, `grok models` is run once to let the CLI refresh it
/// (the CLI owns the file and its lock; this client never writes it).
final class GrokClient {
    private let grokHome = homeDir.appendingPathComponent(".grok")
    private var lastRefresh: Date?

    private func auth() -> (key: String, expires: Date?)? {
        guard let data = try? Data(contentsOf: grokHome.appendingPathComponent("auth.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        for case let entry as [String: Any] in json.values {
            if let key = entry.string("key"), !key.isEmpty { return (key, ISO.parse(entry.string("expires_at"))) }
        }
        return nil
    }

    private func refreshToken() async {
        if let last = lastRefresh, Date().timeIntervalSince(last) < 600 { return }
        lastRefresh = Date()
        let bin = grokHome.appendingPathComponent("bin/grok").path
        guard FileManager.default.isExecutableFile(atPath: bin) else { return }
        await Task.detached(priority: .utility) {
            runProcess(bin, ["models"], timeout: 45, captureOutput: false)
        }.value
    }

    func fetch() async throws -> GrokPlan {
        guard var a = auth() else { throw ClientError.notConfigured }
        if let exp = a.expires, exp < Date().addingTimeInterval(60) {
            await refreshToken()
            a = auth() ?? a
        }
        do {
            return try await request(a.key)
        } catch ClientError.http(401) {
            await refreshToken()
            guard let fresh = auth() else { throw ClientError.notConfigured }
            do {
                return try await request(fresh.key)
            } catch ClientError.http(let code) where [401, 402, 403, 404].contains(code) {
                // Logged in but no plan with billing access.
                throw ClientError.notConfigured
            }
        } catch ClientError.http(let code) where [402, 403, 404].contains(code) {
            throw ClientError.notConfigured
        }
    }

    private func request(_ key: String) async throws -> GrokPlan {
        let json = try await getJSON(URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits")!, headers: [
            "Authorization": "Bearer \(key)",
            "Accept": "application/json",
            "User-Agent": "grok-cli headroom",
        ])
        guard let c = json.dict("config") else { throw ClientError.badResponse }
        let period = c.dict("currentPeriod")
        let type = (period?.string("type") ?? "").replacingOccurrences(of: "USAGE_PERIOD_TYPE_", with: "").lowercased()
        let products = (c["productUsage"] as? [[String: Any]] ?? []).compactMap { p -> (String, Double)? in
            guard let n = p.string("product") else { return nil }
            return (n, p.double("usagePercent") ?? 0)
        }
        return GrokPlan(percent: c.double("creditUsagePercent") ?? 0,
                        periodStart: ISO.parse(period?.string("start") ?? c.string("billingPeriodStart")),
                        periodEnd: ISO.parse(period?.string("end") ?? c.string("billingPeriodEnd")),
                        periodName: type.isEmpty ? "period" : type,
                        products: products, fetchedAt: Date())
    }
}

// MARK: - Codex plan limits

struct CodexLimits {
    var all: [LimitEntry]
    var plan: String?
    /// Workspace spend limit set by an admin, nil when there is none.
    var spend: LimitEntry?
    /// Prepaid credits left, e.g. "120 credits left", nil without credits.
    var credits: String?
    var fetchedAt: Date
}

/// Reads Codex rate limits with the ChatGPT token in ~/.codex/auth.json (shared by the Codex CLI and the
/// ChatGPT desktop app), from the endpoint Codex's own usage view calls. Codex owns the token; this never writes it.
final class CodexClient {
    func fetch() async throws -> CodexLimits {
        guard let data = try? Data(contentsOf: homeDir.appendingPathComponent(".codex/auth.json")),
              let tokens = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?.dict("tokens"),
              let token = tokens.string("access_token") else { throw ClientError.notConfigured }
        var headers = ["Authorization": "Bearer \(token)", "Accept": "application/json", "User-Agent": "codex-cli headroom"]
        headers["ChatGPT-Account-Id"] = tokens.string("account_id")
        return Self.parse(try await getJSON(URL(string: "https://chatgpt.com/backend-api/wham/usage")!, headers: headers))
    }

    static func parse(_ json: [String: Any], now: Date = Date()) -> CodexLimits {
        let rl = json.dict("rate_limit")
        let all = [("primary", rl?.dict("primary_window")), ("secondary", rl?.dict("secondary_window"))].compactMap { id, w -> LimitEntry? in
            guard let w else { return nil }
            let window = w.double("limit_window_seconds")
            return LimitEntry(id: id, name: windowName(window), percent: w.double("used_percent") ?? 0,
                              resetsAt: w.double("reset_at").map { Date(timeIntervalSince1970: $0) }, window: window)
        }
        return CodexLimits(all: all, plan: json.string("plan_type")?.capitalized, spend: parseSpend(json),
                           credits: parseCredits(json), fetchedAt: now)
    }

    /// `spend_control.individual_limit` only reports the share left, not amounts.
    static func parseSpend(_ json: [String: Any]) -> LimitEntry? {
        guard let sc = json.dict("spend_control"), let l = sc.dict("individual_limit"),
              let left = l.double("remaining_percent") else { return nil }
        let reached = sc["reached"] as? Bool == true || l["reached"] as? Bool == true
        return LimitEntry(id: "spend", name: "Spend limit", percent: reached ? 100 : min(100, max(0, 100 - left)),
                          resetsAt: l.double("reset_at").map { Date(timeIntervalSince1970: $0) })
    }

    /// `credits.balance` comes as a string or a number.
    static func parseCredits(_ json: [String: Any]) -> String? {
        guard let c = json.dict("credits"), c["has_credits"] as? Bool == true, c["unlimited"] as? Bool != true else { return nil }
        guard let balance = c.double("balance") ?? c.string("balance").flatMap(Double.init) else { return nil }
        return "\(balance.rounded() == balance ? String(format: "%.0f", balance) : String(format: "%.2f", balance)) credits left"
    }

    /// Paid plans have a 5h and a weekly window, the free plan a single 30-day one.
    static func windowName(_ seconds: Double?) -> String {
        guard let h = seconds.map({ Int($0 / 3600) }), h > 0 else { return "Limit" }
        switch h {
        case 5: return "Session (5h)"
        case 168: return "Weekly"
        case 720: return "Monthly"
        default: return h % 24 == 0 ? "\(h / 24) days" : "\(h)h"
        }
    }
}

// MARK: - Antigravity plan limits

struct AntigravityGroup {
    var name: String
    /// Buckets ordered short-window first (e.g. Session (5h), Weekly).
    var limits: [LimitEntry]
}

struct AntigravityLimits {
    var groups: [AntigravityGroup]
    var fetchedAt: Date

    /// Flat list for the menu bar gauges and hover panel, labeled with both group and window.
    var all: [LimitEntry] {
        groups.flatMap { g in
            g.limits.map { e in
                var labeled = e
                let windowLabel = e.name == "Session (5h)" ? "5h" : e.name
                labeled.name = g.name.isEmpty ? e.name : "\(g.name) · \(windowLabel)"
                return labeled
            }
        }
    }

    /// Groups buckets with the same window name across model groups, in first-seen order,
    /// so each dashboard row draws one bar per model group.
    func rows() -> [[(group: Int, entry: LimitEntry)]] {
        var out: [[(group: Int, entry: LimitEntry)]] = []
        for (i, g) in groups.enumerated() {
            for e in g.limits {
                if let idx = out.firstIndex(where: { $0[0].entry.name == e.name }) { out[idx].append((i, e)) }
                else { out.append([(i, e)]) }
            }
        }
        return out
    }
}

/// Reads Antigravity model quota via `agy usage --json`. Auth and token refresh stay entirely inside `agy`.
final class AntigravityClient {
    private var agyCLI: String? {
        var candidates = [
            homeDir.appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/usr/bin/agy",
        ]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            candidates += path.split(separator: ":").map { "\($0)/agy" }
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func fetch() async throws -> AntigravityLimits {
        let stateDir = homeDir.appendingPathComponent(".gemini/antigravity-cli").path
        guard let cli = agyCLI, FileManager.default.fileExists(atPath: stateDir) else { throw ClientError.notConfigured }
        return try await Task.detached(priority: .utility) {
            guard let out = runProcess(cli, ["usage", "--json"], timeout: 20, captureOutput: true, captureErrors: true) else {
                throw ClientError.notConfigured
            }
            let json = Self.decodeJSON(out.output)
            if out.status != 0 || (json?.string("status") != nil && json?.string("status") != "SUCCESS") {
                let errText = [json?.string("error"), json?.string("response"), String(decoding: out.errors, as: UTF8.self)]
                    .compactMap { $0 }.joined(separator: "\n")
                throw Self.cliError(errText)
            }
            guard let json else { throw ClientError.badResponse }
            return try Self.parse(json)
        }.value
    }

    static func decodeJSON(_ data: Data) -> [String: Any]? {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return obj }
        guard let idx = data.firstIndex(of: UInt8(ascii: "{")) else { return nil }
        return try? JSONSerialization.jsonObject(with: data[idx...]) as? [String: Any]
    }

    static func parse(_ json: [String: Any], now: Date = Date()) throws -> AntigravityLimits {
        if let status = json.string("status"), status != "SUCCESS" {
            throw cliError(json.string("error") ?? json.string("response") ?? "Antigravity usage failed")
        }
        let rawGroups = json.dict("command")?.dict("data")?["groups"] as? [[String: Any]] ?? []
        var groups: [AntigravityGroup] = []
        for g in rawGroups {
            let groupName = shortGroupName(g.string("name") ?? "")
            var entries: [(rank: Int, entry: LimitEntry)] = []
            for (i, b) in (g["buckets"] as? [[String: Any]] ?? []).enumerated() {
                guard let remaining = b.double("remaining_fraction") else { continue }
                let used = min(100, max(0, (1 - remaining) * 100))
                let (name, window, rank) = bucketMeta(window: b.string("window"), rawName: b.string("name"))
                let id = b.string("id") ?? "\(groupName)-\(i)"
                entries.append((rank, LimitEntry(id: id, name: name, percent: used,
                                                 resetsAt: ISO.parse(b.string("reset_time")), window: window)))
            }
            let sorted = entries.sorted { $0.rank < $1.rank }.map(\.entry)
            if !sorted.isEmpty { groups.append(AntigravityGroup(name: groupName, limits: sorted)) }
        }
        guard !groups.isEmpty else { throw ClientError.badResponse }
        return AntigravityLimits(groups: groups, fetchedAt: now)
    }

    static func shortGroupName(_ name: String) -> String {
        var s = name.trimmingCharacters(in: .whitespaces)
        if let r = s.range(of: #"\s+models$"#, options: [.regularExpression, .caseInsensitive]) { s.removeSubrange(r) }
        return s.replacingOccurrences(of: " and ", with: " & ")
    }

    private static func bucketMeta(window: String?, rawName: String?) -> (name: String, seconds: TimeInterval?, rank: Int) {
        switch window?.lowercased() {
        case "5h": return ("Session (5h)", 5 * 3600, 0)
        case "daily": return ("Daily", 86400, 1)
        case "weekly": return ("Weekly", 7 * 86400, 2)
        case "monthly": return ("Monthly", 30 * 86400, 3)
        default:
            let fallback = rawName?.replacingOccurrences(of: " Limit Remaining", with: "")
                .trimmingCharacters(in: .whitespaces) ?? "Limit"
            return (fallback.isEmpty ? "Limit" : fallback, nil, 4)
        }
    }

    static func cliError(_ text: String) -> Error {
        let lower = text.lowercased()
        let unconfigured = ["api key", "not logged in", "not authenticated", "unauthenticated", "sign in",
                            "login required", "unknown command", "unknown flag", "not available"]
        if unconfigured.contains(where: { lower.contains($0) }) { return ClientError.notConfigured }
        let line = text.split(whereSeparator: \.isNewline).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return ClientError.notLoggedIn(line.map { String($0.prefix(120)) } ?? "agy usage failed")
    }
}

// MARK: - AWS Bedrock usage

/// Which AWS profile and regions to read Bedrock metrics from.
struct BedrockConfig: Equatable {
    /// nil means the AWS CLI's default credential chain.
    var profile: String?
    var regions: [String]
    /// Set by the user rather than guessed from ~/.aws; guessed configs that fail are hidden instead of shown as errors.
    var explicit = false

    var key: String { "\(profile ?? "")|\(regions.joined(separator: ","))" }
    var label: String { ([profile ?? "default"] + regions).joined(separator: " · ") }
}

struct BedrockUsage {
    /// Claude token counts per UTC hour and Bedrock model id (e.g. `au.anthropic.claude-sonnet-5`).
    var hours: [Int: [String: Agg]]
    var config: BedrockConfig
    var fetchedAt: Date
}

/// Reads account-wide Claude usage on Bedrock from the `AWS/Bedrock` CloudWatch metrics, through the AWS CLI
/// so SSO, credential_process and every other credential source work exactly as they do in a terminal.
/// Hourly sums are cached per region so models that went quiet keep their history.
final class BedrockClient {
    private struct Cache: Codable {
        var key = ""
        var regions: [String: [Int: [String: Agg]]] = [:]
    }

    private static let metrics = ["InputTokenCount", "OutputTokenCount", "CacheReadInputTokenCount", "CacheWriteInputTokenCount", "Invocations"]
    private let cacheFile = appSupportDir.appendingPathComponent("bedrock-cloudwatch.json")
    private var cache: Cache?

    private var awsCLI: String? {
        ["/opt/homebrew/bin/aws", "/usr/local/bin/aws", "/usr/local/aws-cli/aws", "/usr/bin/aws"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Settings first, then the environment (when launched from a terminal), then ~/.aws/config.
    static func config() -> BedrockConfig? {
        let env = ProcessInfo.processInfo.environment
        let configFile = env["AWS_CONFIG_FILE"].map { URL(fileURLWithPath: $0) } ?? homeDir.appendingPathComponent(".aws/config")
        let profiles = parseProfiles((try? String(contentsOf: configFile, encoding: .utf8)) ?? "")
        let hasCredentials = FileManager.default.fileExists(atPath: homeDir.appendingPathComponent(".aws/credentials").path)

        let setProfile = UserDefaults.standard.string(forKey: Prefs.bedrockProfile).flatMap { $0.isEmpty ? nil : $0 }
        let profile = setProfile ?? env["AWS_PROFILE"] ?? (profiles["default"] != nil || profiles.count != 1 ? nil : profiles.keys.first)
        guard setProfile != nil || env["AWS_PROFILE"] != nil || !profiles.isEmpty || hasCredentials else { return nil }

        let setRegions = (UserDefaults.standard.string(forKey: Prefs.bedrockRegions) ?? "")
            .split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
        let profileRegion: String? = profiles[profile ?? "default"] ?? nil
        let fallback = env["AWS_REGION"] ?? env["AWS_DEFAULT_REGION"] ?? profileRegion
        let regions = setRegions.isEmpty ? (fallback.map { [$0] } ?? []) : setRegions
        return BedrockConfig(profile: profile, regions: regions, explicit: setProfile != nil || !setRegions.isEmpty)
    }

    /// Profile name to region from an AWS config file (`[default]` and `[profile name]` sections).
    private static func parseProfiles(_ text: String) -> [String: String?] {
        var out: [String: String?] = [:]
        var current: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                let name = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                current = name == "default" ? "default" : name.hasPrefix("profile ") ? String(name.dropFirst(8)).trimmingCharacters(in: .whitespaces) : nil
                if let current, out[current] == nil { out[current] = .some(nil) }
            } else if let current, let eq = line.firstIndex(of: "="),
                      line[..<eq].trimmingCharacters(in: .whitespaces) == "region" {
                out[current] = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return out
    }

    func fetch() async throws -> BedrockUsage {
        guard let cli = awsCLI, let config = Self.config() else { throw ClientError.notConfigured }
        guard !config.regions.isEmpty else { throw ClientError.notLoggedIn("No AWS region set, choose one under Settings > AWS Bedrock") }

        if cache == nil {
            cache = (try? Data(contentsOf: cacheFile)).flatMap { try? JSONDecoder().decode(Cache.self, from: $0) } ?? Cache()
        }
        if cache!.key != config.key { cache = Cache(key: config.key) }

        var firstError: Error?
        var succeeded = 0
        for region in config.regions {
            do {
                let fresh = try await Task.detached(priority: .utility) { try Self.query(cli, profile: config.profile, region: region) }.value
                var merged = cache!.regions[region] ?? [:]
                fresh.forEach { merged[$0.key] = $0.value }
                let minHour = Int(Date().timeIntervalSince1970 / 3600) - Ledger.retentionDays * 24
                cache!.regions[region] = merged.filter { $0.key >= minHour }
                succeeded += 1
            } catch {
                firstError = firstError ?? error
            }
        }
        // With every region failing there is nothing new to show; surface the error (the UI keeps the last values).
        if let firstError, succeeded == 0 { throw firstError }
        if let data = try? JSONEncoder().encode(cache!) { try? data.write(to: cacheFile, options: .atomic) }

        var hours: [Int: [String: Agg]] = [:]
        for byHour in cache!.regions.values {
            for (h, byModel) in byHour {
                for (m, a) in byModel { hours[h, default: [:]][m, default: Agg(calls: 0)].add(a) }
            }
        }
        return BedrockUsage(hours: hours, config: config, fetchedAt: Date())
    }

    /// One GetMetricData call per region: a SEARCH over every model id, hourly sums for the last 30 days.
    private static func query(_ cli: String, profile: String?, region: String) throws -> [Int: [String: Agg]] {
        let names = metrics.map { "MetricName=\"\($0)\"" }.joined(separator: " OR ")
        let queries: [[String: Any]] = [[
            "Id": "bedrock",
            "Expression": "SEARCH('{AWS/Bedrock,ModelId} (\(names))', 'Sum', 3600)",
            "Label": "${PROP('Dim.ModelId')}|${PROP('MetricName')}",
            "ReturnData": true,
        ]]
        let queryJSON = String(data: try JSONSerialization.data(withJSONObject: queries), encoding: .utf8)!
        let now = Date()
        let end = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 3600).rounded(.up) * 3600)
        let start = end.addingTimeInterval(-Double(Ledger.retentionDays) * 86400)
        let iso = ISO8601DateFormatter()

        var args = ["cloudwatch", "get-metric-data", "--region", region,
                    "--start-time", iso.string(from: start), "--end-time", iso.string(from: end),
                    "--metric-data-queries", queryJSON, "--output", "json", "--no-cli-pager"]
        if let profile { args += ["--profile", profile] }

        guard let out = runProcess(cli, args, timeout: 60, captureErrors: true) else { throw ClientError.notConfigured }
        guard out.status == 0 else { throw cliError(String(decoding: out.errors, as: UTF8.self), profile: profile) }
        guard let json = try? JSONSerialization.jsonObject(with: out.output) as? [String: Any] else { throw ClientError.badResponse }
        return parse(json)
    }

    static func parse(_ json: [String: Any]) -> [Int: [String: Agg]] {
        var hours: [Int: [String: Agg]] = [:]
        for r in json["MetricDataResults"] as? [[String: Any]] ?? [] {
            let parts = (r.string("Label") ?? "").components(separatedBy: "|")
            guard parts.count == 2 else { continue }
            let model = parts[0], metric = parts[1]
            let lower = model.lowercased()
            guard lower.contains("claude") || lower.contains("anthropic") else { continue }
            let stamps = r["Timestamps"] as? [String] ?? []
            let values = r["Values"] as? [NSNumber] ?? []
            for (ts, v) in zip(stamps, values) {
                guard let date = ISO.parse(ts) else { continue }
                let n = v.intValue
                var a = Agg(calls: 0)
                switch metric {
                case "InputTokenCount": a.input = n
                case "OutputTokenCount": a.output = n
                case "CacheReadInputTokenCount": a.cacheRead = n
                case "CacheWriteInputTokenCount": a.cacheWrite5m = n
                case "Invocations": a.calls = n
                default: continue
                }
                hours[Int(date.timeIntervalSince1970 / 3600), default: [:]][model, default: Agg(calls: 0)].add(a)
            }
        }
        return hours
    }

    private static func cliError(_ stderr: String, profile: String?) -> Error {
        let s = stderr.lowercased()
        let login = "aws sso login" + (profile.map { " --profile \($0)" } ?? "")
        if s.contains("sso") && (s.contains("expired") || s.contains("refresh") || s.contains("token")) {
            return ClientError.notLoggedIn("AWS session expired, run \(login)")
        }
        if s.contains("accessdenied") || s.contains("not authorized") {
            return ClientError.notLoggedIn("Missing cloudwatch:GetMetricData permission")
        }
        if s.contains("unable to locate credentials") || s.contains("could not be found") {
            return ClientError.notLoggedIn("No AWS credentials for \(profile ?? "default profile")")
        }
        let line = stderr.split(whereSeparator: \.isNewline).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return ClientError.notLoggedIn(line.map { String($0.prefix(120)) } ?? "AWS CLI failed")
    }
}
