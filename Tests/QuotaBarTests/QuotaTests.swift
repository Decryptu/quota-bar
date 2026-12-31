import XCTest
@testable import QuotaBar

final class QuotaTests: XCTestCase {
    private func date(_ string: String) -> Date { parseISODate(string)! }

    private func credits(expiresAt: Date?) -> ResetCredits {
        ResetCredits(available: 1, expiresAt: expiresAt, title: nil, redeemID: "grant")
    }

    func testResetDescriptionThatJustPassedStaysInThePast() {
        let text = "Resets Dec 17 at 5am (Europe/Paris)"
        let reset = date("2026-12-17T04:00:00Z")
        XCTAssertEqual(parseResetDescription(text, now: date("2026-12-17T03:59:00Z")), reset)
        XCTAssertEqual(parseResetDescription(text, now: date("2026-12-17T04:02:00Z")), reset)
        XCTAssertEqual(parseResetDescription("Resets Jan 2 at 5am (Europe/Paris)", now: date("2026-12-30T12:00:00Z")),
                       date("2027-01-02T04:00:00Z"))
    }

    func testResetDescriptionWithAYear() throws {
        let text = "Resets Jan 7, 2027 at 5am (Europe/Paris) · day 1 of 7"
        let reset = date("2027-01-07T04:00:00Z")
        XCTAssertEqual(parseResetDescription(text, now: date("2026-12-31T08:00:00Z")), reset)
        XCTAssertEqual(parseResetDescription(text, now: date("2027-01-07T04:02:00Z")), reset)
        XCTAssertEqual(parseResetDescription("Resets Jan 7, 2027 at 5:30pm (Europe/Paris)"), date("2027-01-07T16:30:00Z"))

        let json = #"[{"provider":"claude","source":"claude","usage":{"secondary":{"usedPercent":0,"windowMinutes":10080,"resetDescription":"\#(text)"}}}]"#
        let report = try QuotaReader.decode(Data(json.utf8), provider: .claude)
        XCTAssertEqual(report.lanes.first?.window.reset, reset)
    }

    func testWarmUpPicksALightGeminiModel() {
        let list = "Fetching available models...\ngemini-4-neon-low\tNeon\ngemini-4-hydrogen-high\tHydrogen\ngemini-4-hydrogen-low\tHydrogen\nclaude-opus-5-5-low\tOpus"
        XCTAssertEqual(QuotaWake.geminiModel(in: list), "gemini-4-hydrogen-low")
        XCTAssertEqual(QuotaWake.geminiModel(in: "gemini-3.8-flash-low\tFlash"), "gemini-3.8-flash-low")
        XCTAssertEqual(QuotaWake.geminiModel(in: "gemini-5-new-low\tNew"), "gemini-5-new-low")
        XCTAssertNil(QuotaWake.geminiModel(in: "claude-opus-5-5-low\tOpus"))
        XCTAssertNil(QuotaWake.geminiModel(in: "Sign in required"))
    }

    func testTimeOnlyResetUsesTheNextOccurrence() {
        XCTAssertEqual(parseResetDescription("Resets 11:20pm (Europe/Paris) · 3h of 5h", now: date("2026-12-17T20:00:00Z")),
                       date("2026-12-17T22:20:00Z"))
    }

    func testResetIsResolvedOnceWhenDecoded() throws {
        let json = #"[{"provider":"claude","source":"claude","usage":{"primary":{"usedPercent":5,"windowMinutes":300,"resetDescription":"Resets 11:20pm (Europe/Paris)"},"secondary":{"usedPercent":72,"windowMinutes":10080,"resetsAt":"2026-12-24T04:00:00Z"}}}]"#
        let report = try QuotaReader.decode(Data(json.utf8), provider: .claude)
        XCTAssertNil(report.problem)
        XCTAssertEqual(report.lanes.first?.window.reset, date("2026-12-24T04:00:00Z"))
        XCTAssertNotNil(report.sessionLane?.window.reset)
        XCTAssertTrue(report.activeSession)
    }

    private func failure(_ message: String) throws -> Report {
        let data = try JSONSerialization.data(withJSONObject: [["provider": "claude", "error": ["message": message]]])
        return try QuotaReader.decode(data, provider: .claude)
    }

    func testOtherFailuresArentReportedAsSignedOut() throws {
        let empty = try QuotaReader.decode(Data(), provider: .claude)
        XCTAssertNil(empty.fix)
        XCTAssertEqual(empty.problem, "Couldn’t fetch quota. Check sign-in and connection.")
        for message in [
            "Claude CLI session timed out.",
            "Could not parse Claude usage: Missing Current session.",
            "Claude CLI /usage returned a subscription notice without session quota data. Local cost and token history remain available.",
            "Claude OAuth usage endpoint is rate limited by Anthropic right now. If it keeps happening, run `claude logout && claude login`, then try again."
        ] {
            let report = try failure(message)
            XCTAssertNil(report.fix, message)
            XCTAssertEqual(report.problem, message)
        }
    }

    func testSignInFailuresOfferAFixAndKeepTheMessage() throws {
        for message in [
            "Claude CLI is not logged in.",
            "Claude CLI authentication error. Run `claude login`.",
            "Claude OAuth credentials missing. Run `claude` to authenticate.",
            "Claude OAuth request unauthorized. Run `claude` to re-authenticate.",
            "Codex auth.json not found. Run `codex login` to sign in.",
            "Antigravity CLI is signed out. Run agy in a terminal to sign in, then retry."
        ] {
            let report = try failure(message)
            XCTAssertNotNil(report.fix, message)
            XCTAssertTrue(report.problem?.contains(message) == true)
        }
    }

    func testUnreadableResetsKeepTheLastKnownOnes() {
        let now = date("2026-12-23T12:00:00Z")
        let previous = Report(resets: credits(expiresAt: now.addingTimeInterval(60)))
        let kept = Report(resetsUnavailable: true).keepingLastKnown(from: previous, now: now)
        XCTAssertEqual(kept.resets?.stale, true)
        XCTAssertNil(Report().keepingLastKnown(from: previous, now: now).resets, "No resets left")
        XCTAssertNil(Report(resetsUnavailable: true)
            .keepingLastKnown(from: previous, now: now.addingTimeInterval(120)).resets, "Expired")
    }

    func testSkippedResetCheckKeepsTheLastKnownOnes() {
        let now = date("2026-12-23T12:00:00Z")
        let previous = Report(resets: credits(expiresAt: now.addingTimeInterval(60)))
        let skipped = Report(resetsSkipped: true)
        XCTAssertEqual(skipped.keepingLastKnown(from: previous, now: now).resets, previous.resets)
        XCTAssertNil(skipped.keepingLastKnown(from: previous, now: now.addingTimeInterval(120)).resets, "Expired")
        let unavailable = Report(resetsUnavailable: true).keepingLastKnown(from: previous, now: now)
        XCTAssertEqual(skipped.keepingLastKnown(from: unavailable, now: now).resets?.stale, true, "Still unconfirmed")
    }

    func testAmbiguousRedemptionsAreUnknown() {
        func isUnknown(_ outcome: ResetOutcome) -> Bool {
            if case .unknown = outcome { true } else { false }
        }
        XCTAssertTrue(isUnknown(.failed(URLError(.timedOut), service: "Claude")))
        XCTAssertTrue(isUnknown(.failed(URLError(.networkConnectionLost), service: "Claude")))
        XCTAssertFalse(isUnknown(.failed(URLError(.notConnectedToInternet), service: "Claude")))
        for status in [0, 200, 408, 500, 503] { XCTAssertTrue(isUnknown(.unexpected(status: status, service: "Claude"))) }
        for status in [400, 404, 429] { XCTAssertFalse(isUnknown(.unexpected(status: status, service: "Claude"))) }
    }
}
