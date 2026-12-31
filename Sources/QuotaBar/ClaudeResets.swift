import Foundation
import os

/// Reads Claude's banked limit resets ("Full reset") from the same usage endpoint Claude Code uses,
/// and redeems one when the user confirms it. Both use Claude Code's own sign-in.
enum ClaudeResets {
    enum Reading: Sendable {
        case none
        case available(ResetCredits)
        /// The sign-in has expired or the request failed: resets may still exist.
        case unavailable
    }

    private struct Credentials: Decodable {
        struct OAuth: Decodable {
            let accessToken: String
            let expiresAt: Double?
        }
        let claudeAiOauth: OAuth
    }

    private struct Usage: Decodable {
        struct Status: Decodable {
            struct Grant: Decodable {
                let id: String
                let label: String?
                let usable_now: Bool?
                let type: String?
                let resets_left: Int
                let ends_at: String?
                let paused: Bool?
            }
            let eligible: Bool?
            let grants: [Grant]?
            let next_grant_id: String?
        }
        let cedar_ember: Status?
    }

    static func fetch() async -> Reading {
        let (token, version) = await Task.detached(priority: .utility) {
            (accessToken(), cliVersion())
        }.value
        guard let token, let version,
              let url = URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1") else { return .unavailable }

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Resets are only reported to Claude Code surfaces.
        request.setValue("claude-cli/\(version) (external, cli)", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let usage = try? JSONDecoder().decode(Usage.self, from: data) else { return .unavailable }
        guard let status = usage.cedar_ember, status.eligible == true else { return .none }

        let grants = (status.grants ?? []).filter { $0.resets_left > 0 && $0.paused != true }
        let count = grants.reduce(0) { $0 + $1.resets_left }
        guard count > 0 else { return .none }
        let expiries = grants.compactMap { grant in
            parseISODate(grant.ends_at).map { (date: $0, grant: grant) }
        }
        let soonest = expiries.min { $0.date < $1.date }
        // Claude only accepts its next grant, so offer exactly that one.
        let next = grants.first { $0.id == status.next_grant_id }
        let first = next ?? soonest?.grant ?? grants.first
        return .available(ResetCredits(
            available: count,
            expiresAt: soonest?.date,
            title: first?.type == "full" ? "Full reset (Weekly + 5 hr)" : first?.label,
            redeemID: next?.id,
            usableNow: next?.usable_now ?? false
        ))
    }

    /// Redeems one grant. Called only after the user confirms; sends a single POST and never retries.
    static func redeem(grantID: String, requestID: String) async -> ResetOutcome {
        let (token, version, organization) = await Task.detached(priority: .userInitiated) {
            (accessToken(), cliVersion(), organizationID())
        }.value
        guard let token else { return .declined("Claude Code’s sign-in has expired. Open Claude Code, then try again.") }
        guard let version, let organization,
              let url = URL(string: "https://api.anthropic.com/api/organizations/\(organization)/reset_rate_limits")
        else { return .declined("Couldn’t find your Claude Code account.") }

        var request = URLRequest(url: url, timeoutInterval: 35)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("claude-cli/\(version) (external, cli)", forHTTPHeaderField: "User-Agent")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "program": "cedar_ember",
            "grant_id": grantID,
            "request_id": requestID
        ])

        struct Response: Decodable {
            let result: String?
            let reason: String?
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            return .failed(error, service: "Claude")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            return .declined("Claude Code’s sign-in has expired. Open Claude Code, then try again.")
        }
        guard status == 200, let body = try? JSONDecoder().decode(Response.self, from: data),
              let result = body.result else {
            return .unexpected(status: status, service: "Claude")
        }
        switch result {
        case "reset": return .reset
        case "not_limited": return .declined("Your Claude usage doesn’t need a reset right now. Nothing was used.")
        case "already_used": return .declined("That reset was already used.")
        case "cooldown": return .declined("Claude resets are cooling down. Try again later.")
        default:
            return .declined("Claude didn’t use the reset (\(body.reason ?? result)).")
        }
    }

    private static func organizationID() -> String? {
        struct Config: Decodable {
            struct Account: Decodable { let organizationUuid: String? }
            let oauthAccount: Account?
        }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONDecoder().decode(Config.self, from: data))?.oauthAccount?.organizationUuid
    }

    /// Reads Claude Code's OAuth token through `security`, which Claude Code itself uses,
    /// so no keychain prompt appears. An expired token is skipped rather than refreshed,
    /// to avoid rotating Claude Code's credentials.
    private static func accessToken() -> String? {
        guard let output = run("/usr/bin/security",
                               ["find-generic-password", "-s", "Claude Code-credentials", "-w"]),
              let credentials = try? JSONDecoder().decode(Credentials.self, from: output) else { return nil }
        let oauth = credentials.claudeAiOauth
        if let expiresAt = oauth.expiresAt, Date(timeIntervalSince1970: expiresAt / 1_000) < Date() {
            return nil
        }
        return oauth.accessToken
    }

    /// Identifies one installed binary, so its version is only asked for again after an update.
    private struct Install: Hashable {
        let path: String
        let modified: Date?
        let size: Int?
        let inode: Int?

        init(_ executable: String) {
            path = URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
            let attributes = try? FileManager.default.attributesOfItem(atPath: path)
            modified = attributes?[.modificationDate] as? Date
            size = attributes?[.size] as? Int
            inode = attributes?[.systemFileNumber] as? Int
        }
    }

    private static let knownVersions = OSAllocatedUnfairLock(initialState: [Install: String]())

    private static func cliVersion() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["\(home)/.local/bin/claude", "\(home)/.bun/bin/claude",
                          "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        // Several installs can coexist; the server rejects old CLI versions, so report the newest.
        let versions = candidates.filter(FileManager.default.isExecutableFile).compactMap { executable -> String? in
            let install = Install(executable)
            if let known = knownVersions.withLock({ $0[install] }) { return known }
            guard let output = run(executable, ["--version"]),
                  let version = String(decoding: output, as: UTF8.self)
                      .split(whereSeparator: \.isWhitespace).first.map(String.init),
                  version.first?.isNumber == true else { return nil }
            knownVersions.withLock { $0[install] = version }
            return version
        }
        return versions.max { $0.compare($1, options: .numeric) == .orderedAscending }
    }

    private static func run(_ executable: String, _ arguments: [String]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        do { try process.run() } catch { return nil }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        // A command that ignores the first signal would otherwise block refreshes for good.
        let killTimeout = DispatchWorkItem {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timeout)
        DispatchQueue.global().asyncAfter(deadline: .now() + 17, execute: killTimeout)
        defer {
            timeout.cancel()
            killTimeout.cancel()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }
}
