import Foundation

/// The provider versions CrossPoint was last tested with, live. Both change often, and CrossPoint reads things neither documents
/// (docs/LIMITATIONS.md), so a newer one is worth knowing about when something goes wrong. It never blocks anything.
enum TestedVersions {
    static let claude = "2.1.339", codex = "0.173.0"

    /// "2.1.339 (Claude Code)" or "codex-cli 0.173.0" → [2, 1, 339].
    static func numbers(_ s: String) -> [Int]? {
        s.firstMatch(of: /(\d+)\.(\d+)\.(\d+)/).flatMap { m in Int(m.1).flatMap { a in Int(m.2).flatMap { b in Int(m.3).map { [a, b, $0] } } } }
    }
    static func newer(_ version: String, than tested: String) -> Bool {
        guard let v = numbers(version), let t = numbers(tested) else { return false }
        return t.lexicographicallyPrecedes(v)
    }

    static let installed: @Sendable (AIProvider) async -> String? = { p in
        guard !Home.underTests, let u = ProcessRunner.find(p.rawValue),
              let o = try? await ProcessRunner.run(u, ["--version"], in: FileManager.default.temporaryDirectory, timeout: 10), o.status == 0 else { return nil }
        return numbers(o.stdout).map { $0.map(String.init).joined(separator: ".") }
    }

    /// One line when a provider is newer than what was tested; nil when there is nothing to say.
    static func notice(_ installed: @Sendable (AIProvider) async -> String? = installed) async -> String? {
        var l: [String] = []
        for (p, name, tested) in [(AIProvider.claude, "Claude Code", claude), (.codex, "Codex", codex)] {
            if let v = await installed(p), newer(v, than: tested) { l.append("\(name) \(v) (tested with \(tested))") }
        }
        return l.isEmpty ? nil : "Newer than CrossPoint \(CrossPointVersion.current) was tested with: \(l.joined(separator: ", ")). It normally keeps working. If a switch fails, this is the likely reason."
    }
}
