import Foundation

/// Subscription-only safety. CrossPoint must never cause metered API charges: every CLI it starts runs on the
/// owner's own subscription sign-in, or not at all.
///
/// Two layers:
/// 1. `ChildEnvironment` strips every variable that can switch a CLI to API-key, cloud or gateway billing,
///    plus the variables a hosting Claude Code process leaks into its children (its session id, its desktop
///    proxy URL, its permission plumbing). It is applied to every process `ProcessRunner` starts.
/// 2. `SubscriptionGuard` asks each CLI how it is signed in (a free status command, no model call) and refuses
///    to run Claude Code unless it reports a claude.ai login, or Codex unless it reports a ChatGPT login.
///    This catches API keys configured inside the CLI's own settings, which no environment filter can see.
public enum ChildEnvironment {
    /// Exact names that select metered billing or a different backend.
    static let billingNames: Set<String> = [
        // Anthropic
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "ANTHROPIC_BEDROCK_BASE_URL",
        "ANTHROPIC_VERTEX_BASE_URL", "ANTHROPIC_VERTEX_PROJECT_ID", "ANTHROPIC_FOUNDRY_API_KEY",
        "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_API_KEY_HELPER_TTL_MS",
        "AWS_BEARER_TOKEN_BEDROCK",
        // OpenAI / Codex
        "OPENAI_API_KEY", "CODEX_API_KEY", "OPENAI_BASE_URL", "OPENAI_ORG_ID", "OPENAI_ORGANIZATION", "OPENAI_PROJECT",
        "AZURE_OPENAI_API_KEY", "AZURE_OPENAI_ENDPOINT",
    ]
    /// Prefixes for whole families: anything ANTHROPIC_/OPENAI_ can point a CLI at a paid endpoint.
    static let billingPrefixes = ["ANTHROPIC_", "OPENAI_", "AZURE_OPENAI_"]
    /// Prefixes a hosting agent sets for its own children. Inherited, they make a nested CLI believe it is part
    /// of the host's session (live run 2026-12-06: a nested `claude` refused every write).
    static let hostPrefixes = ["CLAUDE_CODE_", "CLAUDE_AGENT_SDK_", "CLAUDE_PREVIEW_", "CODEX_"]
    static let hostNames: Set<String> = ["CLAUDECODE", "CLAUDE_PID", "CLAUDE_EFFORT"]
    /// The owner's own profile choices survive: which config folder each CLI uses.
    /// CLAUDE_CODE_OAUTH_TOKEN is a subscription login (`claude setup-token`), never read by CrossPoint.
    static let keep: Set<String> = ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "CLAUDE_CODE_OAUTH_TOKEN"]

    /// True when `name` must not reach a child process.
    public static func isBlocked(_ name: String) -> Bool {
        if keep.contains(name) { return false }
        if billingNames.contains(name) || hostNames.contains(name) { return true }
        return (billingPrefixes + hostPrefixes).contains { name.hasPrefix($0) }
    }

    /// `env` without anything that could bill an API or confuse a nested CLI.
    public static func sanitized(_ env: [String: String]) -> [String: String] {
        env.filter { !isBlocked($0.key) }
    }

    /// The names (never the values) that were removed, for diagnostics.
    public static func removedNames(_ env: [String: String]) -> [String] {
        env.keys.filter(isBlocked).sorted()
    }

    /// Billing variables present (host-session variables are expected inside Claude and are not a risk).
    public static func billingRisks(_ env: [String: String]) -> [String] {
        env.keys.filter { !keep.contains($0) && (billingNames.contains($0) || billingPrefixes.contains(where: $0.hasPrefix)) }.sorted()
    }
}

/// How a CLI says it is signed in.
public enum BillingMode: String, Codable, Sendable, Equatable {
    /// A consumer subscription (claude.ai Pro/Max, ChatGPT plan, Google sign-in): no metered charges.
    case subscription
    /// An API key, cloud account or gateway: metered.
    case metered
    case signedOut
    /// The CLI did not say. Treated as refused in strict mode for Claude and Codex.
    case unknown
}

public struct BillingRefused: Error, LocalizedError, Sendable, Equatable {
    public var provider: AIProvider
    public var mode: BillingMode
    public var detail: String
    public var errorDescription: String? {
        switch mode {
        case .metered:
            return "CrossPoint stopped: \(provider.displayName) is set up to use paid API billing (\(detail)). CrossPoint only runs on your subscription. Sign in with your plan (\(provider.loginCommand)) and remove the API key from the CLI's settings."
        case .signedOut where provider == .codex:
            return "CrossPoint stopped: Codex is signed out. Type /crosspoint:login to sign in with your ChatGPT plan."
        case .signedOut:
            return "CrossPoint stopped: \(provider.displayName) is signed out. Run `\(provider.loginCommand)` and sign in with your plan."
        case .unknown, .subscription:
            return "CrossPoint stopped: could not confirm that \(provider.displayName) uses your subscription (\(detail)). Nothing was sent."
        }
    }
}

public enum SubscriptionGuard {
    /// Reads `claude auth status` (JSON). Only a claude.ai login is a subscription.
    public static func claudeMode(_ text: String) -> (BillingMode, String) {
        guard let d = jsonPart(text).data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            return (.unknown, "unreadable `claude auth status`")
        }
        if (o["loggedIn"] as? Bool) == false { return (.signedOut, "not logged in") }
        let method = (o["authMethod"] as? String ?? "").lowercased()
        let provider = (o["apiProvider"] as? String ?? "firstParty").lowercased()
        if provider != "firstparty" { return (.metered, "apiProvider \(provider)") }
        if method == "claude.ai" || method == "oauth_token" { return (.subscription, method) }
        if method.isEmpty { return (.unknown, "no authMethod") }
        return (.metered, "authMethod \(method)")
    }

    /// The JSON object inside text that may carry warnings around it.
    static func jsonPart(_ t: String) -> String {
        guard let a = t.firstIndex(of: "{"), let b = t.lastIndex(of: "}"), a < b else { return t }
        return String(t[a...b])
    }

    /// Reads `codex login status`. Only a ChatGPT login is a subscription.
    public static func codexMode(_ text: String) -> (BillingMode, String) {
        let t = text.lowercased()
        if t.contains("not logged in") { return (.signedOut, "not logged in") }
        if t.contains("using chatgpt") { return (.subscription, "ChatGPT") }
        if t.contains("api key") || t.contains("apikey") { return (.metered, "API key") }
        return (.unknown, String(text.prefix(80)).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Codex app-server `account/read` result: `{"account":{"type":"chatgpt"|"apiKey"|...}}`.
    public static func codexAccountMode(_ account: [String: Any]?) -> (BillingMode, String) {
        guard let a = account else { return (.signedOut, "no account") }
        switch (a["type"] as? String ?? "").lowercased() {
        case "chatgpt", "chatgptauthtokens": return (.subscription, "ChatGPT \(a["planType"] as? String ?? "")".trimmingCharacters(in: .whitespaces))
        case "": return (.unknown, "no account type")
        case let other: return (.metered, other)
        }
    }

    /// Checks run per process; the sign-in method rarely changes, so a confirmation is reused briefly.
    nonisolated(unsafe) static var cache: [AIProvider: Date] = [:]
    static let lock = NSLock()
    static let reuseFor: TimeInterval = 600

    /// Test hook: replaces the status command runner.
    nonisolated(unsafe) public static var statusRunner: (@Sendable (AIProvider) async -> String?)? = nil

    /// Throws `BillingRefused` unless the provider is confirmed to run on a subscription.
    public static func confirm(_ p: AIProvider) async throws {
        if recentlyConfirmed(p) { return }
        let out: String?
        if let statusRunner { out = await statusRunner(p) } else {
            guard let exe = ProcessRunner.find(p.rawValue) else { throw ContinuityError.missing(p) }
            let o = try? await ProcessRunner.run(exe, p.statusArgs, in: FileManager.default.temporaryDirectory, timeout: 20)
            out = o.map { $0.stdout + $0.stderr }   // Codex prints its status on stderr
        }
        guard let out else { throw BillingRefused(provider: p, mode: .unknown, detail: "status command failed") }
        let (mode, detail) = p == .claude ? claudeMode(out) : codexMode(out)
        guard mode == .subscription else { throw BillingRefused(provider: p, mode: mode, detail: detail) }
        remember(p)
    }

    static func recentlyConfirmed(_ p: AIProvider) -> Bool {
        lock.withLock { cache[p].map { Date().timeIntervalSince($0) < reuseFor } ?? false }
    }
    static func remember(_ p: AIProvider) { lock.withLock { cache[p] = Date() } }

    public static func forget() { lock.withLock { cache = [:] } }
}
