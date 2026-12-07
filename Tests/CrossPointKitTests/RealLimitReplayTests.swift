import XCTest
@testable import CrossPointKit

/// GENUINE data, replayed: every plan-limit record Claude Code has ever written on this Mac, as the detector would have
/// seen it at that moment. Opt-in (CROSSPOINT_REPLAY_REAL_LIMITS=1), read-only, prints counts only and uses no quota.
/// It proves detection against real limits; it does not prove a live handoff at a real limit.
final class RealLimitReplayTests: XCTestCase {
    func testEveryRealLimitOnThisMacIsRecognised() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CROSSPOINT_REPLAY_REAL_LIMITS"] == "1", "opt-in")
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let dir = Home.user.appendingPathComponent(".claude/projects")
        var seen: [String: Int] = [:], exact = 0, fromText = 0, others = 0
        for case let u as URL in FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)! where u.pathExtension == "jsonl" && !["crosspoint-sandbox", "vortex-poc-sandbox"].contains(where: u.path.contains) {   // our own rehearsals are not genuine
            guard let text = try? String(contentsOf: u, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") where line.contains("\"isApiErrorMessage\":true") {
                guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let at = (o["timestamp"] as? String).flatMap(f.date(from:)),
                      let error = o["error"] as? String else { continue }
                let message = ((o["message"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
                guard error == "rate_limit", let q = o["quotaLimits"] as? [String: Any], let real = (q["resetsAt"] as? NSNumber)?.doubleValue else {
                    XCTAssertFalse(LimitVerdict.classify(error: error, details: message, snapshot: nil, now: at).confirmed, "\(error) is not a plan limit"); others += 1; continue
                }
                seen["\(o["entrypoint"] ?? "?") \(q["rateLimitType"] ?? "?")", default: 0] += 1
                let v = LimitVerdict.classify(error: error, details: "", snapshot: nil, notice: .fromRecord(o, now: at), now: at)
                if v.confirmed, v.resetsAt == Date(timeIntervalSince1970: real) { exact += 1 }
                // The documented error text alone must lead to the same minute.
                if let t = LimitVerdict.classify(error: error, details: message, snapshot: nil, now: at).resetsAt, abs(t.timeIntervalSince1970 - real) < 60 { fromText += 1 }
            }
        }
        let total = seen.values.reduce(0, +)
        print("REAL LIMITS: \(total) \(seen) · exact from the record: \(exact) · right from the message alone: \(fromText) · other errors correctly ignored: \(others)")
        XCTAssertEqual(exact, total); XCTAssertEqual(fromText, total)
    }
}
