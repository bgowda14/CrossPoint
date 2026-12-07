import XCTest
@testable import CrossPointKit

/// Subscription-only execution (SIMULATED: no model is called).
final class BillingTests: XCTestCase {
    override func tearDown() { SubscriptionGuard.statusRunner = nil; SubscriptionGuard.forget() }

    func testBillingAndHostVariablesAreStripped() {
        let env = ["PATH": "/bin", "HOME": "/h", "ANTHROPIC_API_KEY": "k", "ANTHROPIC_BASE_URL": "http://proxy",
                   "ANTHROPIC_SOMETHING_NEW": "x", "OPENAI_API_KEY": "k", "CODEX_API_KEY": "k", "OPENAI_BASE_URL": "u",
                   "AZURE_OPENAI_API_KEY": "k", "CLAUDE_CODE_USE_BEDROCK": "1",
                   "CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "s", "CLAUDE_CODE_ENTRYPOINT": "claude-desktop", "CLAUDE_PID": "1",
                   "CODEX_SANDBOX": "seatbelt", "CLAUDE_CONFIG_DIR": "/c", "CODEX_HOME": "/x", "CLAUDE_CODE_OAUTH_TOKEN": "sub"]
        let clean = ChildEnvironment.sanitized(env)
        XCTAssertEqual(Set(clean.keys), ["PATH", "HOME", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "CLAUDE_CODE_OAUTH_TOKEN"])
        XCTAssertEqual(ChildEnvironment.billingRisks(env).count, 8)
        XCTAssertFalse(ChildEnvironment.billingRisks(env).contains("CLAUDE_CODE_SESSION_ID"))
    }

    func testChildProcessNeverSeesAnAPIKey() async throws {
        setenv("OPENAI_API_KEY", "should-not-leak", 1); setenv("ANTHROPIC_API_KEY", "should-not-leak", 1)
        defer { unsetenv("OPENAI_API_KEY"); unsetenv("ANTHROPIC_API_KEY") }
        let out = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/env"), [], in: FileManager.default.temporaryDirectory, timeout: 10)
        XCTAssertFalse(out.stdout.contains("should-not-leak"))
        XCTAssertTrue(out.stdout.contains("PATH="))
    }

    func testClaudeStatusParsing() {
        XCTAssertEqual(SubscriptionGuard.claudeMode(#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty"}"#).0, .subscription)
        XCTAssertEqual(SubscriptionGuard.claudeMode(#"{"loggedIn":true,"authMethod":"api_key","apiProvider":"firstParty"}"#).0, .metered)
        XCTAssertEqual(SubscriptionGuard.claudeMode(#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"bedrock"}"#).0, .metered)
        XCTAssertEqual(SubscriptionGuard.claudeMode(#"{"loggedIn":false}"#).0, .signedOut)
        XCTAssertEqual(SubscriptionGuard.claudeMode("garbage").0, .unknown)
    }

    func testCodexStatusParsing() {
        XCTAssertEqual(SubscriptionGuard.codexMode("Logged in using ChatGPT").0, .subscription)
        XCTAssertEqual(SubscriptionGuard.codexMode("Logged in using an API key - sk-***").0, .metered)
        XCTAssertEqual(SubscriptionGuard.codexMode("Not logged in").0, .signedOut)
        XCTAssertEqual(SubscriptionGuard.codexAccountMode(["type": "chatgpt", "planType": "plus"]).0, .subscription)
        XCTAssertEqual(SubscriptionGuard.codexAccountMode(["type": "apiKey"]).0, .metered)
        XCTAssertEqual(SubscriptionGuard.codexAccountMode(nil).0, .signedOut)
    }

    func testMeteredLoginIsRefusedAndNeverCached() async {
        SubscriptionGuard.statusRunner = { _ in #"{"loggedIn":true,"authMethod":"api_key"}"# }
        do { try await SubscriptionGuard.confirm(.claude); XCTFail("metered login must be refused") }
        catch let e as BillingRefused { XCTAssertEqual(e.mode, .metered); XCTAssertTrue(e.localizedDescription.contains("paid API")) }
        catch { XCTFail("\(error)") }
    }

    func testUnknownStatusIsRefused() async {
        SubscriptionGuard.statusRunner = { _ in nil }
        await XCTAssertThrowsAsync(try await SubscriptionGuard.confirm(.codex))
    }

    func testSubscriptionIsConfirmedAndReused() async throws {
        let calls = Counter()
        SubscriptionGuard.statusRunner = { _ in calls.bump(); return "Logged in using ChatGPT" }
        try await SubscriptionGuard.confirm(.codex)
        try await SubscriptionGuard.confirm(.codex)
        XCTAssertEqual(calls.value, 1)
    }
}

final class Counter: @unchecked Sendable {
    private let l = NSLock(); private var n = 0
    func bump() { l.withLock { n += 1 } }
    var value: Int { l.withLock { n } }
}

func XCTAssertThrowsAsync<T>(_ e: @autoclosure () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await e(); XCTFail("expected an error", file: file, line: line) } catch {}
}
