import Foundation

/// Is there a newer release? Once a day the background job asks GitHub for the list of version tags, with
/// `git ls-remote`. Nothing about the owner or a project is part of the request. `setup --update-check off` stops it.
enum UpdateCheck {
    static let repository = "https://github.com/bgowda14/CrossPoint.git"
    struct Seen: Codable, Equatable { var checked: Date; var latest: String? }
    static var file: URL { Home.url.appendingPathComponent("update.json") }
    static func seen() -> Seen? { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Seen.self, from: $0) } }

    /// "v0.1.0-alpha.7" → [0, 1, 0, 7]. A release without "-alpha" comes after its alphas.
    static func order(_ version: String) -> [Int]? {
        guard let m = version.wholeMatch(of: /v?(\d+)\.(\d+)\.(\d+)(?:-alpha\.(\d+))?/),
              let a = Int(m.1), let b = Int(m.2), let c = Int(m.3) else { return nil }
        return [a, b, c, m.4.flatMap { Int($0) } ?? Int.max]
    }

    static func newer(_ version: String, than current: String) -> Bool {
        guard let a = order(version), let b = order(current) else { return false }
        return b.lexicographicallyPrecedes(a)
    }

    /// The highest version in `git ls-remote --tags` output.
    static func latest(in refs: String) -> String? {
        let versions = refs.split(separator: "\n").compactMap { line -> String? in
            guard let tag = line.components(separatedBy: "refs/tags/v").dropFirst().first, order(tag) != nil else { return nil }
            return tag
        }
        return versions.max { newer($1, than: $0) }
    }

    static let fetch: @Sendable () async -> String? = {
        guard !Home.underTests, let git = ProcessRunner.find("git"),
              let out = try? await ProcessRunner.run(git, ["ls-remote", "--tags", "--refs", repository], in: FileManager.default.temporaryDirectory,
                                                     timeout: 20, environment: ["GIT_TERMINAL_PROMPT": "0"]), out.status == 0 else { return nil }
        return out.stdout
    }

    /// Called by the background job every minute; does something once a day. Says each new version once.
    static func run(config: ContinuityConfig = .load(), now: Date = Date(), current: String = CrossPointVersion.current,
                    fetch: @Sendable () async -> String? = fetch, notify: Notifier.Send = Notifier.mac) async {
        guard config.updateCheck != false else { return }
        let before = seen()
        if let before, now.timeIntervalSince(before.checked) < 86_400 { return }
        let found = await fetch().flatMap(latest(in:))
        guard let d = try? JSONEncoder().encode(Seen(checked: now, latest: found ?? before?.latest)) else { return }
        try? d.write(to: file, options: .atomic)
        if let found, found != before?.latest, newer(found, than: current) {
            notify("CrossPoint \(found) is available", "Type /crosspoint:status in Claude to see how to update.")
        }
    }

    /// The newer version the last check found, if any.
    static func available(config: ContinuityConfig = .load(), current: String = CrossPointVersion.current) -> String? {
        guard config.updateCheck != false, let v = seen()?.latest, newer(v, than: current) else { return nil }
        return v
    }

    static let automatic = "To get updates by themselves: /plugin, then Marketplaces, crosspoint, and turn auto-update on."

    static func notice(config: ContinuityConfig = .load(), current: String = CrossPointVersion.current) -> String? {
        available(config: config, current: current).map {
            """
            Update available: CrossPoint \($0) (you have \(current)). In a terminal:
              claude plugin marketplace update crosspoint && claude plugin update crosspoint@crosspoint
            \(automatic)
            """
        }
    }
}
