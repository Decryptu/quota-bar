import Foundation

enum Provider: String, CaseIterable, Sendable {
    case claude, codex, antigravity

    var name: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }

    var symbol: String {
        switch self {
        case .claude: "asterisk"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .antigravity: "sparkle"
        }
    }

    var signInFix: FixAction {
        switch self {
        case .claude: FixAction(title: "Sign in", command: "claude auth login")
        case .codex: FixAction(title: "Sign in", command: "codex login")
        case .antigravity: FixAction(title: "Sign in", command: "agy")
        }
    }
}

struct ResetCredits: Sendable, Equatable {
    let available: Int
    let expiresAt: Date?
    let title: String?
    /// The grant (Claude) or credit (Codex) to redeem next.
    var redeemID: String?
    var usableNow = true
    /// The latest read failed, so this is the last known value.
    var stale = false
}

enum ResetOutcome: Sendable, Equatable {
    case reset
    /// The provider answered, or was never reached: no reset was spent by this request.
    case declined(String)
    /// The request may have been processed, but no clear answer came back.
    case unknown(String)

    /// Classifies a request that ended without a response.
    static func failed(_ error: Error, service: String) -> ResetOutcome {
        let neverSent: Set<URLError.Code> = [
            .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed
        ]
        if let code = (error as? URLError)?.code, neverSent.contains(code) {
            return .declined("Couldn’t reach \(service). Nothing was used.")
        }
        return .unknown("\(service) didn’t answer, so the reset may have been used. Check your quota before trying again.")
    }

    /// Classifies an HTTP response that carries no usable result.
    static func unexpected(status: Int, service: String) -> ResetOutcome {
        if (400..<500).contains(status), status != 408 {
            return .declined("\(service) didn’t accept the request (\(status)).")
        }
        return .unknown("\(service) gave an unclear answer (\(status)), so the reset may have been used. Check your quota before trying again.")
    }
}

func parseISODate(_ string: String?) -> Date? {
    guard let string else { return nil }
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions.insert(.withFractionalSeconds)
    if let date = formatter.date(from: string) { return date }
    formatter.formatOptions.remove(.withFractionalSeconds)
    return formatter.date(from: string)
}

struct FixAction: Sendable, Equatable {
    let title: String
    let command: String
}

struct Window: Decodable, Sendable {
    let usedPercent: Double
    let windowMinutes: Int?
    let resetsAt: String?
    let resetDescription: String?
    /// Resolved once, when the reading is decoded: the text only makes sense relative to that moment.
    let reset: Date?

    private enum CodingKeys: String, CodingKey {
        case usedPercent, windowMinutes, resetsAt, resetDescription
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        usedPercent = try container.decode(Double.self, forKey: .usedPercent)
        windowMinutes = try container.decodeIfPresent(Int.self, forKey: .windowMinutes)
        resetsAt = try container.decodeIfPresent(String.self, forKey: .resetsAt)
        resetDescription = try container.decodeIfPresent(String.self, forKey: .resetDescription)
        reset = parseISODate(resetsAt) ?? parseResetDescription(resetDescription)
    }

    var remaining: Int { Int((100 - min(max(usedPercent, 0), 100)).rounded()) }
}

/// Parses CLI-scraped text like "Resets Dec 17 at 5am (Europe/Paris) · day 2 of 7"
/// or "Resets 11:20pm (Europe/Paris) · 3h of 5h" into a date.
/// Claude adds the year when the reset falls in another one ("Resets Jan 7, 2027 at 5am").
/// Without it, a day and month resolve to the closest year, so a reset that just passed stays in the past.
func parseResetDescription(_ text: String?, now: Date = Date()) -> Date? {
    guard let text else { return nil }
    let pattern = #"Resets\s+(?:([A-Z][a-z]{2})\s+(\d{1,2})(?:,?\s+(\d{4}))?\s+at\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)(?:\s*\(([^)]+)\))?"#
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
          let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    else { return nil }
    func group(_ i: Int) -> String? {
        Range(match.range(at: i), in: text).map { String(text[$0]) }
    }
    guard let hourText = group(4), var hour = Int(hourText), (1...12).contains(hour),
          let meridiem = group(6)?.lowercased()
    else { return nil }
    hour = hour % 12 + (meridiem == "pm" ? 12 : 0)
    let minute = group(5).flatMap(Int.init) ?? 0

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = group(7).flatMap(TimeZone.init(identifier:)) ?? .current

    var components = DateComponents(hour: hour, minute: minute, second: 0)
    // Without a day, take the next occurrence (allow a minute of slack for a reset that is due).
    var searchStart = now.addingTimeInterval(-60)
    if let monthText = group(1), let dayText = group(2), let day = Int(dayText) {
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let month = months.firstIndex(of: monthText.lowercased()) else { return nil }
        components.month = month + 1
        components.day = day
        if let year = group(3).flatMap(Int.init) {
            components.year = year
            return calendar.date(from: components)
        }
        searchStart = now.addingTimeInterval(-182 * 86_400)
    }
    return calendar.nextDate(
        after: searchStart,
        matching: components,
        matchingPolicy: .nextTime
    )
}

enum QuotaPeriod: String, CaseIterable {
    case week = "7d"
    case session = "5h"

    var segmentCount: Int { self == .week ? 7 : 5 }
    var segmentSeconds: Double { self == .week ? 86_400 : 3_600 }
    var unavailable: String {
        self == .week ? "Weekly quota unavailable." : "Five-hour quota unavailable."
    }
}

struct Lane: Sendable {
    let title: String
    let window: Window
}

struct Report: Sendable {
    var lanes: [Lane] = []
    var sessionLane: Lane?
    var problem: String?
    var fix: FixAction?
    var resets: ResetCredits?
    /// Resets couldn't be read, which is different from having none.
    var resetsUnavailable = false
    /// Resets weren't checked this time, so the last known ones still hold.
    var resetsSkipped = false
    var updatedAt: Date?
    var idleSession = false
    var activeSession = false
    var remaining: Int? { lanes.map(\.window.remaining).min() }

    /// Fills in whatever this reading couldn't fetch with the last known values.
    func keepingLastKnown(from previous: Report?, now: Date = Date()) -> Report {
        guard let previous else { return self }
        var report = self
        if problem != nil {
            report.lanes = previous.lanes
            report.sessionLane = previous.sessionLane
            report.updatedAt = previous.updatedAt
        }
        if resets == nil, resetsUnavailable || resetsSkipped, var known = previous.resets,
           known.expiresAt.map({ $0 > now }) ?? true {
            if resetsUnavailable { known.stale = true }
            report.resets = known
        }
        return report
    }

    func lanes(for period: QuotaPeriod) -> [Lane] {
        switch period {
        case .week: lanes
        case .session: sessionLane.map { [$0] } ?? []
        }
    }
}

private struct Payload: Decodable {
    struct Usage: Decodable {
        struct Extra: Decodable {
            let id: String
            let window: Window?
            let usageKnown: Bool?
        }

        struct CodexResetCredits: Decodable {
            struct Credit: Decodable {
                let id: String?
                let status: String?
                let title: String?
                let expires_at: String?
            }
            let credits: [Credit]?
        }

        let primary: Window?
        let secondary: Window?
        let extraRateWindows: [Extra]?
        let codexResetCredits: CodexResetCredits?
    }

    struct ResetSummary: Decodable {
        let available: Int?
        let nextExpiresAt: String?
    }

    struct FetchError: Decodable {
        let message: String?
        let kind: String?
    }

    let provider: String
    let usage: Usage?
    let source: String?
    let error: FetchError?
    let resetCredits: ResetSummary?

    var resets: ResetCredits? {
        let available = (usage?.codexResetCredits?.credits ?? []).filter { $0.status == "available" }
        let count = resetCredits?.available ?? available.count
        guard count > 0 else { return nil }
        let soonest = available.min { (parseISODate($0.expires_at) ?? .distantFuture) < (parseISODate($1.expires_at) ?? .distantFuture) }
        return ResetCredits(
            available: count,
            expiresAt: parseISODate(resetCredits?.nextExpiresAt) ?? parseISODate(soonest?.expires_at),
            title: soonest?.title,
            redeemID: soonest?.id
        )
    }
}

enum QuotaReader {
    private static func isAuthError(_ message: String?) -> Bool {
        guard let lower = message?.lowercased(), !lower.contains("rate limited") else { return false }
        // Phrases from CodexBar's sign-in errors. Single words like "session" or "token"
        // also appear in timeouts and parsing errors.
        let markers = [
            "not logged in", "not signed in", "signed out", "log in again", "sign in",
            "claude login", "claude auth login", "codex login", "authentication error",
            "to authenticate", "authenticate this account", "re-authenticate", "unauthorized",
            "token expired", "credentials expired", "credentials missing", "credentials not found",
            "auth not found"
        ]
        return markers.contains { lower.contains($0) }
    }

    static func decode(_ data: Data, provider: Provider) throws -> Report {
        let decoder = JSONDecoder()
        let payloads = (try? decoder.decode([Payload].self, from: data))
            ?? (try? decoder.decode(Payload.self, from: data)).map { [$0] }
        let payload = payloads?.first(where: { $0.provider == provider.rawValue })
        guard let payload, let usage = payload.usage else {
            let message = payload?.error?.message?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let message, !message.isEmpty else {
                return Report(problem: "Couldn’t fetch quota. Check sign-in and connection.", resetsUnavailable: true)
            }
            if isAuthError(message) {
                return Report(problem: "\(provider.name) CLI isn’t signed in.\n\(message)",
                              fix: provider.signInFix, resetsUnavailable: true)
            }
            return Report(problem: message, resetsUnavailable: true)
        }
        let lanes: [Lane]
        if provider == .antigravity {
            let gemini = usage.extraRateWindows?.first {
                $0.id == "antigravity-quota-summary-gemini-weekly"
                    && $0.usageKnown != false
                    && $0.window?.windowMinutes == 10_080
            }
            lanes = gemini?.window.map { [Lane(title: "Gemini", window: $0)] } ?? []
        } else {
            let windows = [usage.secondary, usage.primary].compactMap { $0 }
            let weekly = windows.first { $0.windowMinutes == 10_080 }
                ?? (provider == .claude && usage.secondary?.windowMinutes == nil ? usage.secondary : nil)
            lanes = weekly.map { [Lane(title: "All models", window: $0)] } ?? []
        }
        let session: Window?
        if provider == .antigravity {
            session = usage.extraRateWindows?.first {
                $0.id == "antigravity-quota-summary-gemini-5h"
                    && $0.usageKnown != false
                    && $0.window?.windowMinutes == 300
            }?.window
        } else {
            session = [usage.primary, usage.secondary].compactMap { $0 }
                .first { $0.windowMinutes == 300 }
        }

        // Warm-up still requires a source that can reliably identify an idle session.
        let wakeSession: Window?
        switch (provider, payload.source) {
        case (.claude, "oauth"), (.claude, "claude"), (.codex, "oauth"):
            wakeSession = usage.primary
        case (.antigravity, "cli"):
            wakeSession = session
        default:
            wakeSession = nil
        }
        // Claude reports an idle window with no reset. Codex and Antigravity instead report a
        // rolling reset of "now + 5h" that moves forward on every poll until a prompt starts it.
        let now = Date()
        let rollingReset = wakeSession?.reset.map { $0.timeIntervalSince(now) > 300 * 60 - 180 } ?? false
        let idleSession = wakeSession?.windowMinutes == 300
            && wakeSession?.usedPercent == 0
            && (rollingReset
                || (wakeSession?.resetsAt == nil && wakeSession?.resetDescription?.isEmpty != false))
        return Report(
            lanes: lanes,
            sessionLane: session.map { Lane(title: provider == .antigravity ? "Gemini" : "All models", window: $0) },
            resets: payload.resets,
            updatedAt: lanes.isEmpty && session == nil ? nil : Date(),
            idleSession: idleSession && !lanes.isEmpty && (lanes.first?.window.usedPercent ?? 100) < 100,
            activeSession: !idleSession && (wakeSession?.reset.map { $0 > now } ?? false)
        )
    }

    static func fetch(_ provider: Provider, claudeResets: Bool) async -> Report {
        guard provider == .claude else { return await fetchUsage(provider) }
        guard claudeResets else {
            var report = await fetchUsage(provider)
            report.resetsUnavailable = false
            report.resetsSkipped = report.resets == nil
            return report
        }
        // CodexBar's Claude CLI source doesn't include banked resets, so read them separately.
        async let usage = fetchUsage(provider)
        async let resets = ClaudeResets.fetch()
        var report = await usage
        switch await resets {
        case .available(let credits):
            report.resets = credits
            report.resetsUnavailable = false
        case .none: report.resetsUnavailable = false
        case .unavailable: report.resetsUnavailable = report.resets == nil
        }
        return report
    }

    private static func fetchUsage(_ provider: Provider) async -> Report {
        await Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            let candidates = [
                "/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI",
                "/opt/homebrew/bin/codexbar", "/usr/local/bin/codexbar"
            ]
            guard let executable = candidates.first(where: fileManager.isExecutableFile(atPath:)) else {
                return Report(
                    problem: "CodexBar helper isn’t installed.",
                    fix: FixAction(title: "Install", command: "brew install --cask codexbar"),
                    resetsUnavailable: true
                )
            }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["usage", "--provider", provider.rawValue, "--format", "json", "--json-only"]
            var environment = ProcessInfo.processInfo.environment
            let localBin = fileManager.homeDirectoryForCurrentUser.appendingPathComponent(".bun/bin").path
            environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(localBin):" + (environment["PATH"] ?? "/usr/bin:/bin")
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let output = Pipe()
            process.standardOutput = output
            do {
                try process.run()
                let timeout = DispatchWorkItem {
                    if process.isRunning { process.terminate() }
                }
                // A helper that ignores the first signal would otherwise block refreshes for good.
                let killTimeout = DispatchWorkItem {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 100, execute: timeout)
                DispatchQueue.global().asyncAfter(deadline: .now() + 105, execute: killTimeout)
                defer {
                    timeout.cancel()
                    killTimeout.cancel()
                }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                var report = try decode(data, provider: provider)
                if process.terminationStatus != 0 { report.idleSession = false }
                return report
            } catch {
                return Report(problem: "Couldn’t run the quota helper.", resetsUnavailable: true)
            }
        }.value
    }
}
