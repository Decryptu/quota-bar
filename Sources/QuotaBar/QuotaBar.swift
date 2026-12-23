import SwiftUI
import Combine
import ServiceManagement

@main
enum QuotaBar {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let controller = StatusBarController()
        app.setActivationPolicy(.accessory)
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}

@MainActor
final class StatusBarController: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = QuotaModel()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var subscription: AnyCancellable?
    private var displayedRings: [RingReading]?
    private var coloredIcon: NSImage?
    private var selectedIcon: NSImage?
    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?

    private struct RingReading: Equatable {
        let provider: Provider
        let remaining: Int?
        let stale: Bool
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: 66)
        statusItem = item
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.imagePosition = .imageOnly
        popover.delegate = self
        // Let the button handle its own click before any outside-click dismissal.
        popover.behavior = .applicationDefined
        // A status item can be clicked again before AppKit's close animation finishes.
        popover.animates = false
        popover.contentViewController = NSHostingController(rootView: QuotaPanel(model: model).onExitCommand { [weak self] in
            self?.popover.close()
        })
        subscription = model.$reports.sink { [weak self] reports in
            self?.updateIcon(reports)
        }
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.close()
        } else {
            model.reloadLoginItemStatus()
            model.refreshIfNeededOnOpen()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            if popover.isShown { monitorOutsideClicks() }
        }
    }

    func popoverWillShow(_ notification: Notification) {
        statusItem?.button?.image = selectedIcon
    }

    func popoverDidClose(_ notification: Notification) {
        statusItem?.button?.image = coloredIcon
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
        localClickMonitor = nil
        globalClickMonitor = nil
    }

    private func monitorOutsideClicks() {
        let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseDown) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            if let window = event.window, window === self.statusItem?.button?.window {
                return event
            }
            let location = event.window?.convertPoint(toScreen: event.locationInWindow)
                ?? event.locationInWindow
            self.dismissPopoverIfOutside(at: location)
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseDown) { [weak self] event in
            self?.dismissPopoverIfOutside(at: event.locationInWindow)
        }
    }

    private func dismissPopoverIfOutside(at location: NSPoint) {
        guard popover.isShown else { return }
        if let button = statusItem?.button, let window = button.window {
            let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
            // macOS routes clicks at the screen edge to the status item too.
            let top = max(frame.maxY, window.screen?.frame.maxY ?? frame.maxY)
            if location.x >= frame.minX, location.x < frame.maxX,
               location.y >= frame.minY, location.y <= top {
                return
            }
        }
        if popover.contentViewController?.view.window?.frame.contains(location) == true {
            return
        }
        popover.close()
    }

    private func updateIcon(_ reports: [Provider: Report]) {
        let readings = Provider.allCases.map { provider in
            let report = reports[provider]
            return RingReading(
                provider: provider,
                remaining: report?.remaining,
                stale: report?.remaining != nil && report?.problem != nil
            )
        }
        guard displayedRings != readings else { return }
        displayedRings = readings

        let renderer = ImageRenderer(content: HStack(spacing: 4) {
            ForEach(readings, id: \.provider) { reading in
                QuotaRing(provider: reading.provider, remaining: reading.remaining, stale: reading.stale)
            }
        })
        renderer.scale = 3
        let image = renderer.nsImage
        image?.size = NSSize(width: 62, height: 18)
        image?.isTemplate = false
        let description = readings.map { reading in
            let value = reading.remaining.map { "\($0)% left" } ?? "unavailable"
            let freshness = reading.stale ? ", last reading" : ""
            return "\(reading.provider.name) \(value)\(freshness)"
        }.joined(separator: " · ")
        image?.accessibilityDescription = description
        coloredIcon = image
        selectedIcon = image?.copy() as? NSImage
        selectedIcon?.isTemplate = true
        statusItem?.button?.image = popover.isShown ? selectedIcon : coloredIcon
        statusItem?.button?.toolTip = description
        statusItem?.button?.setAccessibilityLabel(description)
    }
}

private struct QuotaRing: View {
    let provider: Provider
    let remaining: Int?
    var stale: Bool = false

    var body: some View {
        ZStack {
            Circle().strokeBorder(provider.tint.opacity(0.3), lineWidth: 1.8)
            if let remaining, remaining > 0 {
                Circle()
                    .inset(by: 0.9)
                    .trim(from: 0, to: Double(remaining) / 100)
                    .stroke(provider.tint.opacity(stale ? 0.55 : 1), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            Image(systemName: provider.symbol)
                .font(.system(size: 7, weight: .semibold))
                .foregroundStyle(provider.tint.opacity(remaining == nil ? 0.5 : 1))
        }
        .frame(width: 18, height: 18)
        .accessibilityHidden(true)
    }
}

private extension Provider {
    var tint: Color {
        switch self {
        case .claude: Color(red: 217 / 255, green: 119 / 255, blue: 87 / 255)
        case .codex: Color(red: 79 / 255, green: 133 / 255, blue: 246 / 255)
        case .antigravity: Color(red: 52 / 255, green: 168 / 255, blue: 83 / 255)
        }
    }
}

@MainActor
final class QuotaModel: ObservableObject {
    @Published private(set) var reports: [Provider: Report] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var loginItemStatus = SMAppService.mainApp.status
    @Published private(set) var loginItemError: String?
    @Published private(set) var autoWake = UserDefaults.standard.bool(forKey: "autoWake")
    @Published private(set) var wakeMessages: [Provider: String] = [:]
    @Published private(set) var claudeResets = UserDefaults.standard.object(forKey: "claudeResets") as? Bool ?? true
    private var timer: Timer?
    private var refreshOnNextOpen = false
    private var refreshAgain = false
    private var latestRead: [Provider: ContinuousClock.Instant] = [:]
    private var waking: Set<Provider> = []
    /// Request IDs of redemptions that ended without a clear answer, by grant or credit.
    /// Trying again sends the same ID, so the provider can recognize it as the same request.
    private var unconfirmedRequests: [String: String] = [:]

    func refreshIfNeededOnOpen() {
        guard refreshOnNextOpen else { return }
        refreshOnNextOpen = false
        refresh()
    }

    func copyFix(_ fix: FixAction) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(fix.command, forType: .string)
        refreshOnNextOpen = true
    }

    func runFix(_ fix: FixAction) {
        refreshOnNextOpen = true
        let files = FileManager.default
        let scriptURL = files.temporaryDirectory
            .appendingPathComponent("quota-bar-fix-\(UUID().uuidString).command")
        let script = """
        #!/bin/zsh
        export PATH="$HOME/.local/bin:$HOME/.bun/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
        rm -f "$0"
        printf '\\033[1m$ %s\\033[0m\\n\\n' '\(fix.command)'
        \(fix.command)
        status=$?
        echo ""
        if [ $status -eq 0 ]; then
          echo "Done! Return to Quota Bar to see your updated quota."
        else
          echo "Command exited with status $status."
        fi
        """
        do {
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
            let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
            if files.fileExists(atPath: terminal.path) {
                NSWorkspace.shared.open([scriptURL], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
            } else {
                NSWorkspace.shared.open(scriptURL)
            }
        } catch {
            copyFix(fix)
        }
    }

    @Published private(set) var redeeming: Set<Provider> = []

    /// Asks for confirmation, then redeems one reset. Cancel is the default button,
    /// so Return or Escape never uses a reset by accident.
    func confirmAndRedeem(_ provider: Provider) {
        guard !redeeming.contains(provider), let report = reports[provider],
              let resets = report.resets, let id = resets.redeemID, resets.usableNow, !resets.stale else { return }

        let usage = [("5-hour", report.sessionLane), ("Weekly", report.lanes.first)]
            .compactMap { label, lane in lane.map { "\(label): \(100 - $0.window.remaining)% used" } }
            .joined(separator: " · ")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Use your \(provider.name) reset now?"
        alert.informativeText = """
        This uses 1 \(resets.title ?? "reset") and can’t be undone. \
        You have \(resets.available) available.
        \(usage.isEmpty ? "" : "\nCurrent usage: \(usage)")\
        \(unconfirmedRequests[id] == nil ? "" : "\n\nYour last attempt couldn’t be confirmed and may already have used it.")
        """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Use Reset")
        alert.buttons[1].hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        redeeming.insert(provider)
        let requestID = unconfirmedRequests[id] ?? UUID().uuidString.lowercased()
        unconfirmedRequests[id] = requestID
        Task {
            let outcome = switch provider {
            case .claude: await ClaudeResets.redeem(grantID: id, requestID: requestID)
            case .codex: await CodexResets.redeem(creditID: id, requestID: requestID)
            case .antigravity: ResetOutcome.declined("Antigravity has no resets.")
            }
            redeeming.remove(provider)
            let title: String, detail: String
            switch outcome {
            case .reset:
                title = "\(provider.name) limits reset"
                detail = "Your reset was used. Quota Bar is refreshing your quota."
            case .declined(let message):
                title = "\(provider.name) reset not used"
                detail = message
            case .unknown(let message):
                title = "Couldn’t confirm the \(provider.name) reset"
                detail = message
            }
            if case .unknown = outcome {} else { unconfirmedRequests[id] = nil }
            refresh()
            showAlert(title, detail, style: outcome == .reset ? .informational : .warning)
        }
    }

    /// Runs from the run loop rather than the current task: a modal alert inside a main-actor
    /// task would hold back every other one, including the refresh, until it's dismissed.
    private func showAlert(_ title: String, _ detail: String, style: NSAlert.Style) {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                let alert = NSAlert()
                alert.alertStyle = style
                alert.messageText = title
                alert.informativeText = detail
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    func setClaudeResets(_ enabled: Bool) {
        claudeResets = enabled
        UserDefaults.standard.set(enabled, forKey: "claudeResets")
        if enabled { refresh() } else { reports[.claude]?.resets = nil }
    }

    func setAutoWake(_ enabled: Bool) {
        autoWake = enabled
        UserDefaults.standard.set(enabled, forKey: "autoWake")
        guard enabled else { return }
        for provider in Provider.allCases where !waking.contains(provider) {
            UserDefaults.standard.removeObject(forKey: Self.wakeKey(provider))
            wakeMessages[provider] = nil
        }
        refresh()
    }

    var opensAtLogin: Bool {
        loginItemStatus == .enabled || loginItemStatus == .requiresApproval
    }

    func reloadLoginItemStatus() {
        let status = SMAppService.mainApp.status
        if loginItemStatus != status { loginItemStatus = status }
    }

    func setOpensAtLogin(_ enabled: Bool) {
        loginItemError = nil
        defer { reloadLoginItemStatus() }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginItemError = enabled
                ? "Couldn’t turn on Open at Login."
                : "Couldn’t turn off Open at Login."
        }
    }

    init() {
        // Replaced by nextWake in 1.3.0.
        Provider.allCases.forEach { UserDefaults.standard.removeObject(forKey: "lastWakeAttempt.\($0.rawValue)") }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        // The running refresh may predate whatever prompted this one, so read again afterwards.
        guard !refreshing else {
            refreshAgain = true
            return
        }
        refreshing = true
        Task {
            await withTaskGroup(of: Void.self) { group in
                for provider in Provider.allCases {
                    group.addTask {
                        let reading = await self.read(provider)
                        // Warm-ups run on their own so they don't hold back the other readings.
                        if reading?.idleSession == true { Task { await self.wakeIfDue(provider) } }
                    }
                }
            }
            refreshing = false
            if refreshAgain {
                refreshAgain = false
                refresh()
            }
        }
    }

    /// Fetches and stores one reading, unless a fetch that started later has already been stored.
    @discardableResult
    private func read(_ provider: Provider) async -> Report? {
        let started = ContinuousClock.now
        let reading = await QuotaReader.fetch(provider, claudeResets: claudeResets)
        if let latest = latestRead[provider], latest > started { return nil }
        latestRead[provider] = started
        var report = reading.keepingLastKnown(from: reports[provider])
        if provider == .claude, !claudeResets { report.resets = nil }
        reports[provider] = report
        // A running window makes an earlier warm-up failure irrelevant.
        if reading.activeSession, !waking.contains(provider) { wakeMessages[provider] = nil }
        return reading
    }

    private static func wakeKey(_ provider: Provider) -> String { "nextWake.\(provider.rawValue)" }

    private func delayNextWake(_ provider: Provider, by seconds: TimeInterval) {
        UserDefaults.standard.set(Date().addingTimeInterval(seconds), forKey: Self.wakeKey(provider))
    }

    private func wakeIfDue(_ provider: Provider) async {
        guard autoWake, !waking.contains(provider) else { return }
        if let next = UserDefaults.standard.object(forKey: Self.wakeKey(provider)) as? Date,
           next > Date() { return }

        waking.insert(provider)
        defer { waking.remove(provider) }
        // Saved before sending, so quitting midway can't cause a second prompt.
        delayNextWake(provider, by: 5 * 3_600)
        wakeMessages[provider] = "Starting five-hour window…"
        let outcome = await QuotaWake.send(provider)
        let reading = await read(provider)

        if reading?.activeSession == true {
            wakeMessages[provider] = "Five-hour window started."
            return
        }
        switch outcome {
        case .sent:
            wakeMessages[provider] = "Warm-up sent. Waiting for a confirmed reset time."
        case .failed(let problem):
            wakeMessages[provider] = problem
            delayNextWake(provider, by: 15 * 60)
        }
    }
}

private struct QuotaPanel: View {
    @ObservedObject var model: QuotaModel
    @State private var period = QuotaPeriod.week
    @State private var copiedCommand: String?

    private func copy(_ fix: FixAction) {
        model.copyFix(fix)
        copiedCommand = fix.command
        let command = fix.command
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedCommand == command { copiedCommand = nil }
        }
    }

    var body: some View {
        TimelineView(.everyMinute) { context in
            panel(now: max(context.date, .now))
        }
    }

    private func panel(now: Date) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Quota Bar").font(.headline)
                    Text(model.refreshing ? "Refreshing quotas…" : period == .week ? "7-day quotas" : "5-hour quotas")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { model.refresh() } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut("r")
                .disabled(model.refreshing)
                .help("Refresh quota readings")
            }

            Picker("Quota period", selection: $period) {
                ForEach(QuotaPeriod.allCases, id: \.self) { period in
                    Text(period.rawValue).tag(period)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            ForEach(Provider.allCases, id: \.self) { provider in
                Divider()
                providerSection(provider, now: now)
            }

            Divider()
            VStack(alignment: .leading) {
                Toggle("Quota Warm-up", isOn: Binding(
                    get: { model.autoWake },
                    set: { model.setAutoWake($0) }
                ))
                .help("Sends one tiny prompt when a provider reports an idle five-hour window. Uses plan quota.")

                Toggle("Claude Limit Resets", isOn: Binding(
                    get: { model.claudeResets },
                    set: { model.setClaudeResets($0) }
                ))
                .help("Checks for free Claude resets with your Claude Code sign-in.")

                HStack {
                    Toggle("Open at Login", isOn: Binding(
                        get: { model.opensAtLogin },
                        set: { model.setOpensAtLogin($0) }
                    ))
                    Spacer()
                    Button("Quit") { NSApplication.shared.terminate(nil) }
                        .buttonStyle(.bordered)
                        .keyboardShortcut("q")
                }

                if let error = model.loginItemError {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
                if model.loginItemStatus == .requiresApproval {
                    Button("Approve in System Settings") {
                        SMAppService.openSystemSettingsLoginItems()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
        }
        .padding(16)
        .frame(width: 344)
    }

    private func countdown(to reset: Date, from now: Date) -> String {
        let seconds = reset.timeIntervalSince(now)
        guard seconds > 0 else { return "reset due" }
        let hours = Int(seconds / 3_600)
        let minutes = Int(seconds / 60)
        if hours >= 24 { return "in \(hours / 24)d and \(hours % 24)h" }
        if hours > 0 { return "in \(hours)h and \(minutes % 60)m" }
        if minutes > 0 { return "in \(minutes)m" }
        return "in <1m"
    }

    private func timeBar(reset: Date, now: Date) -> some View {
        let segmentsLeft = reset.timeIntervalSince(now) / period.segmentSeconds
        return VStack(alignment: .leading, spacing: 3) {
            Text("Time left")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 3) {
                ForEach(0..<period.segmentCount, id: \.self) { segment in
                    let fill = min(max(segmentsLeft - Double(segment), 0), 1)
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 1).fill(.secondary.opacity(0.15))
                            if fill > 0 {
                                Rectangle()
                                    .fill(.secondary.opacity(0.65))
                                    .frame(width: geometry.size.width * fill)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 1))
                    }
                }
            }
            .frame(height: 4)
        }
        .transaction { $0.disablesAnimations = true }
        .accessibilityHidden(true)
    }

    private func resetRow(_ resets: ResetCredits, provider: Provider) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.counterclockwise.circle.fill")
                .foregroundStyle(provider.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(resets.available == 1 ? "1 reset available" : "\(resets.available) resets available")
                    .font(.callout.weight(.medium))
                if let expiry = resets.expiresAt {
                    Text("Expires \(expiry.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if resets.stale {
                    Text(provider == .claude ? "Open Claude Code to check it again" : "Couldn’t check it just now")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if model.redeeming.contains(provider) {
                ProgressView().controlSize(.small)
            } else if resets.redeemID != nil {
                Button("Use…") { model.confirmAndRedeem(provider) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!resets.usableNow || resets.stale)
                    .help(resets.usableNow
                          ? "Use \(resets.title ?? "a reset") after confirming"
                          : "This reset can’t be used right now")
            }
        }
        .padding(8)
        .background(provider.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
    }

    private func providerSection(_ provider: Provider, now: Date) -> some View {
        let report = model.reports[provider]
        let lanes = report?.lanes(for: period) ?? []
        let remaining = lanes.map(\.window.remaining).min()
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                QuotaRing(provider: provider, remaining: remaining, stale: remaining != nil && report?.problem != nil)
                Text(provider.name).font(.subheadline.weight(.semibold))
            }
            ForEach(lanes, id: \.title) { lane in
                let remaining = lane.window.remaining
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(lane.title).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(remaining)% quota left").monospacedDigit().fontWeight(.semibold)
                    }
                    .accessibilityElement(children: .combine)
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(provider.tint.opacity(0.16))
                            if remaining > 0 {
                                Capsule()
                                    .fill(provider.tint)
                                    .frame(width: geometry.size.width * CGFloat(remaining) / 100)
                            }
                        }
                    }
                    .frame(height: 5)
                    .transaction { $0.animation = nil }
                    .accessibilityHidden(true)
                    if let date = lane.window.reset {
                        timeBar(reset: date, now: now)
                            .padding(.top, 2)
                        let dateLabel = date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
                        Text("Resets \(dateLabel) · \(countdown(to: date, from: now))")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    } else if let description = lane.window.resetDescription, !description.isEmpty {
                        Text(description).font(.caption).foregroundStyle(.secondary)
                    } else if period == .session, lane.window.resetsAt == nil, lane.window.usedPercent == 0 {
                        Text("Starts with your first message")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
            }
            if let resets = report?.resets, resets.available > 0 {
                resetRow(resets, provider: provider)
            }
            if model.autoWake, let message = model.wakeMessages[provider] {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
            if let problem = report?.problem {
                Text(problem).font(.caption).foregroundStyle(.secondary)
                if let fix = report?.fix {
                    HStack(spacing: 6) {
                        HStack(spacing: 6) {
                            Text(fix.command)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Spacer(minLength: 0)
                            Button { copy(fix) } label: {
                                Image(systemName: copiedCommand == fix.command ? "checkmark" : "doc.on.doc")
                                    .font(.caption2)
                                    .foregroundStyle(copiedCommand == fix.command ? .green : .secondary)
                            }
                            .buttonStyle(.plain)
                            .help(copiedCommand == fix.command ? "Copied" : "Copy “\(fix.command)”")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))

                        Button { model.runFix(fix) } label: {
                            Label(fix.title, systemImage: "terminal")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Run “\(fix.command)” in Terminal")
                    }
                }
                if !lanes.isEmpty, let date = report?.updatedAt {
                    Text("Last reading \(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if report == nil {
                Text("Checking quota…").font(.caption).foregroundStyle(.secondary)
            } else if lanes.isEmpty {
                Text(period.unavailable).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
