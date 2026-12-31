import Foundation

/// A provider's usage windows, as it reports them itself: Claude through its status line (subscribers, interactive
/// sessions), Codex through its app-server. Codex's primary and secondary windows are stored by length.
public struct LimitSnapshot: Codable, Sendable, Equatable {
    public var provider: AIProvider
    public var session: String
    public var at: Date
    public var fiveHourPercent: Double?
    public var fiveHourResets: Date?
    public var sevenDayPercent: Double?
    public var sevenDayResets: Date?
    public var model: String?

    public init(provider: AIProvider = .claude, session: String, at: Date = Date(), fiveHourPercent: Double? = nil, fiveHourResets: Date? = nil,
                sevenDayPercent: Double? = nil, sevenDayResets: Date? = nil, model: String? = nil) {
        self.provider = provider; self.session = session; self.at = at; self.fiveHourPercent = fiveHourPercent; self.fiveHourResets = fiveHourResets
        self.sevenDayPercent = sevenDayPercent; self.sevenDayResets = sevenDayResets; self.model = model
    }

    /// Reads the status-line JSON (`rate_limits.five_hour.used_percentage`, `resets_at` in epoch seconds).
    public static func fromStatusLine(_ o: [String: Any], at: Date = Date()) -> LimitSnapshot? {
        guard let session = o["session_id"] as? String else { return nil }
        let rl = o["rate_limits"] as? [String: Any] ?? [:]
        func w(_ k: String) -> (Double?, Date?) {
            guard let x = rl[k] as? [String: Any] else { return (nil, nil) }
            return ((x["used_percentage"] as? NSNumber)?.doubleValue, (x["resets_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) })
        }
        let (fp, fr) = w("five_hour"), (sp, sr) = w("seven_day")
        return LimitSnapshot(session: session, at: at, fiveHourPercent: fp, fiveHourResets: fr, sevenDayPercent: sp, sevenDayResets: sr,
                                   model: (o["model"] as? [String: Any])?["id"] as? String)
    }
}

extension LimitSnapshot {
    /// Codex's `account/rateLimits/read` result.
    public static func fromCodex(_ r: [String: Any], at: Date = Date()) -> LimitSnapshot {
        var s = LimitSnapshot(provider: .codex, session: "account", at: at)
        let rl = r["rateLimits"] as? [String: Any] ?? [:]
        for k in ["primary", "secondary"] {
            guard let w = rl[k] as? [String: Any] else { continue }
            let pct = (w["usedPercent"] as? NSNumber)?.doubleValue
            let reset = (w["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            let long = (w["windowDurationMins"] as? NSNumber).map { $0.intValue > 1440 } ?? (k == "secondary")
            if long { s.sevenDayPercent = pct; s.sevenDayResets = reset } else { s.fiveHourPercent = pct; s.fiveHourResets = reset }
        }
        return s
    }
}

/// The limit named by Claude Code itself when it stops: first the record it writes next to the error (exact reset),
/// else the documented error text ("You've hit your 5-hour limit · resets 12:10pm (Europe/Paris)").
/// This works in every kind of session, including ones without a status line.
public struct ClaudeLimitNotice: Sendable, Equatable {
    public var kind: LimitVerdict.Kind
    public var resetsAt: Date
    public var source: String

    /// The newest error in the last part of a transcript, if it is recent.
    public static func fromTranscript(_ path: String, now: Date = Date(), within: TimeInterval = 120) -> ClaudeLimitNotice? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
        guard let d = try? h.readToEnd() else { return nil }
        for line in String(decoding: d, as: UTF8.self).split(separator: "\n").reversed() where line.contains("\"isApiErrorMessage\":true") {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let at = (o["timestamp"] as? String).flatMap(f.date(from:)), abs(now.timeIntervalSince(at)) <= within else { return nil }
            return fromRecord(o, now: now)
        }
        return nil
    }

    /// Claude can still refuse for a moment after the reset it named. That means "in a minute", not "tomorrow at this time".
    static let justPassed: TimeInterval = 600
    static func soon(_ at: Date, _ now: Date) -> Date { at > now ? at : now.addingTimeInterval(60) }

    public static func fromRecord(_ o: [String: Any], now: Date) -> ClaudeLimitNotice? {
        guard o["error"] as? String == "rate_limit", let q = o["quotaLimits"] as? [String: Any], q["status"] as? String == "rejected",
              let r = (q["resetsAt"] as? NSNumber)?.doubleValue, r > now.timeIntervalSince1970 - justPassed, let t = q["rateLimitType"] as? String else { return nil }
        let kind: LimitVerdict.Kind = t == "five_hour" ? .fiveHour : t == "seven_day" ? .sevenDay : .modelLimit
        return ClaudeLimitNotice(kind: kind, resetsAt: soon(Date(timeIntervalSince1970: r), now), source: "Claude's error record")
    }

    public static func fromMessage(_ text: String, now: Date = Date()) -> ClaudeLimitNotice? {
        let re = try! NSRegularExpression(pattern: #"hit your (.{1,30}?) limit\s*·\s*resets (?:([A-Z][a-z]{2}) (\d{1,2}),?(?: at)? )?(\d{1,2})(?::(\d{2}))?(am|pm) \(([A-Za-z0-9_+\-/]+)\)"#)
        guard let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func g(_ i: Int) -> String? { Range(m.range(at: i), in: text).map { String(text[$0]) } }
        guard let name = g(1)?.lowercased(), let h12 = g(4).flatMap({ Int($0) }), let tz = g(7).flatMap({ TimeZone(identifier: $0) }) else { return nil }
        var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
        var want = DateComponents(); want.hour = h12 % 12 + (g(6) == "pm" ? 12 : 0); want.minute = g(5).flatMap { Int($0) } ?? 0; want.second = 0
        if let mon = g(2), let i = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"].firstIndex(of: mon) { want.month = i + 1; want.day = g(3).flatMap { Int($0) } }
        guard let next = cal.nextDate(after: now.addingTimeInterval(-justPassed), matching: want, matchingPolicy: .nextTime) else { return nil }
        let at = soon(next, now)
        let kind: LimitVerdict.Kind = ["5-hour", "session", "five-hour"].contains(name) ? .fiveHour : ["weekly", "7-day"].contains(name) ? .sevenDay : .modelLimit
        return ClaudeLimitNotice(kind: kind, resetsAt: at, source: "Claude's limit message")
    }
}

/// What a Claude `StopFailure` means for continuity. A reset time is only ever one
/// Claude reported; when it is not known the verdict says so instead of guessing.
public struct LimitVerdict: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case fiveHour = "five_hour", sevenDay = "seven_day", fiveHourAndSevenDay = "five_hour+seven_day"
        case modelLimit = "model_limit", modelLimitUnconfirmed = "model_limit_unconfirmed", fiveHourUnconfirmed = "five_hour_unconfirmed"
        case sevenDayUnconfirmed = "seven_day_unconfirmed", rateLimitUnconfirmed = "rate_limit_unconfirmed"
        case authFailure = "auth_failure", accountRestriction = "account_restriction", billing
        case outageOrCapacity = "outage_or_capacity", outputLimit = "output_limit", contextExhausted = "context_exhausted"
        case invalidRequest = "invalid_request", modelUnavailable = "model_unavailable", unknown

        public static func label(_ raw: String?) -> String {
            switch raw {
            case "five_hour": "Claude's 5-hour limit"
            case "seven_day": "Claude's weekly limit"
            case "five_hour+seven_day": "Claude's 5-hour and weekly limits"
            case "model_limit": "a limit on the Claude model you were using"
            case "manual": "you moved it to Codex"
            default: "a Claude limit that is not confirmed"
            }
        }
    }
    public var error: String
    public var kind: Kind
    /// A real plan limit: a full window in the status line, or Claude naming the limit and its reset.
    public var confirmed: Bool
    /// When Claude can work again: the latest reset among the windows that are full.
    public var resetsAt: Date?
    public var why: String

    /// A usage limit of some kind (confirmed or not), as opposed to auth, outage, context and so on.
    public var isUsageLimit: Bool { confirmed || kind.rawValue.hasSuffix("_unconfirmed") }

    /// How full a window must be to count as the cause: spent, not merely near (a 429 at 95% can be a passing error).
    static let fullPercent = 100.0

    public static func classify(error: String, details: String, snapshot: LimitSnapshot?, notice: ClaudeLimitNotice? = nil, now: Date = Date()) -> LimitVerdict {
        let low = details.lowercased()
        func v(_ k: Kind, _ why: String) -> LimitVerdict { LimitVerdict(error: error, kind: k, confirmed: false, resetsAt: nil, why: why) }
        switch error {
        case "rate_limit": break
        case "authentication_failed", "cloud_credential_error": return v(.authFailure, "sign-in failed: not a usage limit")
        case "oauth_org_not_allowed", "account_on_hold": return v(.accountRestriction, "account restricted: not a usage limit")
        case "billing_error": return v(.billing, "billing problem: not a usage limit")
        case "server_error": return v(.outageOrCapacity, "server error or overload: retry, not a usage limit")
        case "max_output_tokens": return v(.outputLimit, "the answer was too long: not a usage limit")
        case "model_not_found": return v(.modelUnavailable, "model not available")
        case "invalid_request":
            if low.contains("prompt is too long") || low.contains("context") { return v(.contextExhausted, "conversation too long for the model") }
            return v(.invalidRequest, "invalid request")
        default: return v(.unknown, "StopFailure \(error)")
        }
        // rate_limit: a temporary 429 looks identical, so require proof from Claude. Windows can overlap: the latest reset counts.
        var full: [(Kind, Date)] = []
        if let s = snapshot {
            if let p = s.fiveHourPercent, p >= fullPercent, let r = s.fiveHourResets, r > now { full.append((.fiveHour, r)) }
            if let p = s.sevenDayPercent, p >= fullPercent, let r = s.sevenDayResets, r > now { full.append((.sevenDay, r)) }
        }
        var sources = full.isEmpty ? [] : ["the status line"]
        if let n = notice ?? ClaudeLimitNotice.fromMessage(details, now: now), n.resetsAt > now {
            full.append((n.kind, n.resetsAt)); sources.append(n.source)
        }
        if let last = full.max(by: { $0.1 < $1.1 }) {
            let kinds = Set(full.map(\.0))
            return LimitVerdict(error: error, kind: kinds.isSuperset(of: [.fiveHour, .sevenDay]) ? .fiveHourAndSevenDay : last.0, confirmed: true,
                                resetsAt: last.1, why: "confirmed by \(sources.joined(separator: " and "))")
        }
        if ["opus limit", "sonnet limit", "haiku limit", "model limit"].contains(where: low.contains) {
            return v(.modelLimitUnconfirmed, "the message names a model limit; reset time unknown")
        }
        if ["weekly", "7-day", "seven-day"].contains(where: low.contains) { return v(.sevenDayUnconfirmed, "names the weekly limit; reset unknown") }
        if ["5-hour", "five-hour", "five hour", "session limit"].contains(where: low.contains) {
            return v(.fiveHourUnconfirmed, "names the 5-hour limit; reset unknown")
        }
        return v(.rateLimitUnconfirmed, "nothing from Claude confirms a plan limit: may be a temporary 429; reset unknown")
    }
}
