import Cocoa
import Foundation
import UserNotifications

struct WatchConfig: Codable {
    var pollIntervalSeconds: Int
    var resumePrompt: String
    var resumeSpacingMinutes: Int
    var resetSafetyDelayMinutes: Int

    init(
        pollIntervalSeconds: Int = 300,
        resumePrompt: String = "继续任务",
        resumeSpacingMinutes: Int = 3,
        resetSafetyDelayMinutes: Int = 3
    ) {
        self.pollIntervalSeconds = pollIntervalSeconds
        self.resumePrompt = resumePrompt
        self.resumeSpacingMinutes = resumeSpacingMinutes
        self.resetSafetyDelayMinutes = resetSafetyDelayMinutes
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pollIntervalSeconds = try container.decodeIfPresent(Int.self, forKey: .pollIntervalSeconds) ?? 300
        resumePrompt = try container.decodeIfPresent(String.self, forKey: .resumePrompt) ?? "继续任务"
        resumeSpacingMinutes = try container.decodeIfPresent(Int.self, forKey: .resumeSpacingMinutes) ?? 3
        resetSafetyDelayMinutes = try container.decodeIfPresent(Int.self, forKey: .resetSafetyDelayMinutes) ?? 3
    }

    static let fallback = WatchConfig()
}

struct StatusSnapshot: Codable {
    let generatedAt: String
    let quota: QuotaSnapshot?
    let threads: [TaskSnapshot]
}

struct OnceSnapshot: Codable {
    struct ResumeResult: Codable {
        let threadId: String
        let status: String?
        let result: String?
    }

    let generatedAt: String
    let results: [ResumeResult]?
}

struct QuotaSnapshot: Codable {
    let source: String?
    let updatedAt: String?
    let planType: String?
    let fiveHour: QuotaWindow?
    let weekly: QuotaWindow?
    let credits: Credits?
    let error: String?
}

struct QuotaWindow: Codable {
    let usedPercent: Double?
    let remainingPercent: Double?
    let resetsAt: String?
    let limitWindowSeconds: Double?
    let resetDescription: String?
}

struct Credits: Codable {
    let remaining: Double?
    let unlimited: Bool?
    let hasCredits: Bool?
}

struct TaskSnapshot: Codable {
    let threadId: String
    let title: String?
    let cwd: String?
    let updatedAt: String?
    let archived: Bool?
    let goalId: String?
    let goalStatus: String?
    let tokensUsed: Int?
    let lastActivityAt: String?
    let recentActivity: String?
    let watchState: String?
    let lastResult: String?
    let nextResumeAt: String?

    var displayTitle: String {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? threadId : trimmed
    }

    var isWatched: Bool {
        watchState != nil && watchState != "unwatched"
    }

    var idFragment: String {
        String(threadId.prefix(8))
    }
}

struct RuntimeError: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

final class CodexQuotaWatchApp: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let dashboard = DashboardViewController()
    private let decoder = JSONDecoder()
    private var timer: Timer?
    private var config = WatchConfig.fallback
    private var snapshot: StatusSnapshot?
    private var lastError: String?
    private var isRefreshing = false
    private var isAutoResuming = false
    private var lastResultNotifications: Set<String> = []
    private let toolRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    func applicationDidFinishLaunching(_ notification: Notification) {
        keepMenuBarAppResident()
        NSApp.setActivationPolicy(.accessory)
        config = loadConfig()

        if let button = statusItem.button {
            button.title = "Codex ..."
            button.action = #selector(togglePopover)
            button.target = self
        }

        dashboard.onRefresh = { [weak self] in self?.refreshNow() }
        dashboard.onAddByThreadId = { [weak self] in self?.addByThreadId() }
        dashboard.onOpenConfig = { [weak self] in
            guard let self else { return }
            self.dashboard.showSettings(config: self.config)
        }
        dashboard.onSaveSettings = { [weak self] next in self?.saveSettings(next) }
        dashboard.onShowConfigFile = { [weak self] in
            guard let self else { return }
            NSWorkspace.shared.activateFileViewerSelecting([self.configURL()])
        }
        dashboard.onQuit = { NSApp.terminate(nil) }
        dashboard.onWatch = { [weak self] threadId in self?.watchThread(threadId) }
        dashboard.onUnwatch = { [weak self] threadId in self?.unwatchThread(threadId) }
        dashboard.onResume = { [weak self] threadId in self?.resumeThread(threadId) }
        dashboard.onCopy = { threadId in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(threadId, forType: .string)
        }
        dashboard.onOpenThread = { [weak self] threadId in self?.openThread(threadId) }

        popover.behavior = .transient
        popover.contentSize = NSSize(width: 560, height: 570)
        popover.contentViewController = dashboard

        renderDashboard()
        refreshNow()
        scheduleTimer()
        DispatchQueue.main.async { [weak self] in
            self?.keepMenuBarAppResident()
        }
    }

    private func keepMenuBarAppResident() {
        ProcessInfo.processInfo.disableAutomaticTermination("Codex Task Resumer runs from the menu bar")
        ProcessInfo.processInfo.disableSuddenTermination()
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            renderDashboard()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    @objc private func refreshNow() {
        guard !isRefreshing else { return }
        isRefreshing = true
        renderDashboard()
        runInBackground { [weak self] in
            guard let self else { return }
            do {
                let status = try self.loadStatus()
                DispatchQueue.main.async {
                    self.snapshot = status
                    self.lastError = nil
                    self.isRefreshing = false
                    self.renderDashboard()
                }
                self.runAutoResumeOnce()
            } catch {
                DispatchQueue.main.async {
                    if self.snapshot == nil {
                        self.lastError = "\(error)"
                    } else {
                        self.lastError = nil
                        self.notify("Codex refresh failed", body: "\(error)")
                    }
                    self.isRefreshing = false
                    self.renderDashboard()
                }
            }
        }
    }

    private func runAutoResumeOnce() {
        DispatchQueue.main.async {
            guard !self.isAutoResuming else { return }
            self.isAutoResuming = true
            runInBackground { [weak self] in
                guard let self else { return }
                defer {
                    DispatchQueue.main.async {
                        self.isAutoResuming = false
                    }
                }
                do {
                    let once = try self.runOnce()
                    self.notifyResumeResults(once.results ?? [])
                    let status = try self.loadStatus()
                    DispatchQueue.main.async {
                        self.snapshot = status
                        self.renderDashboard()
                    }
                } catch {
                    self.notify("Codex auto resume failed", body: "\(error)")
                }
            }
        }
    }

    private func renderDashboard() {
        statusItem.button?.title = title(for: snapshot?.quota)
        dashboard.render(
            snapshot: snapshot,
            isRefreshing: isRefreshing,
            error: lastError,
            latest: latestActivityTasks(limit: 5),
            watched: watchedTasks(limit: 8),
            config: config
        )
    }

    private func latestActivityTasks(limit: Int) -> [TaskSnapshot] {
        Array((snapshot?.threads ?? [])
            .sorted { lhs, rhs in activityDate(lhs) > activityDate(rhs) }
            .prefix(limit))
    }

    private func watchedTasks(limit: Int) -> [TaskSnapshot] {
        Array((snapshot?.threads ?? [])
            .filter { $0.isWatched }
            .sorted { lhs, rhs in activityDate(lhs) > activityDate(rhs) }
            .prefix(limit))
    }

    private func activityDate(_ task: TaskSnapshot) -> Date {
        comparableDate(task.lastActivityAt) ?? comparableDate(task.updatedAt) ?? .distantPast
    }

    private func watchThread(_ threadId: String) {
        runCommandAndRefresh(["watch-thread", threadId], notificationTitle: "Codex thread watched")
    }

    private func unwatchThread(_ threadId: String) {
        runCommandAndRefresh(["unwatch-thread", threadId], notificationTitle: "Codex thread removed")
    }

    private func resumeThread(_ threadId: String) {
        runCommandAndRefresh(["resume", threadId], notificationTitle: "Codex resume requested")
    }

    private func addByThreadId() {
        let alert = NSAlert()
        alert.messageText = "Add Thread to Watch"
        alert.informativeText = "Paste a full thread id, prefix, or any unique id fragment."
        alert.addButton(withTitle: "Watch")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        input.placeholderString = "019..."
        alert.accessoryView = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let query = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return }
        let matches = matchThreadsById(query)

        if matches.count == 1, let task = matches.first {
            watchThread(task.threadId)
            return
        }

        showThreadIdMatches(matches, query: query)
    }

    private func showThreadIdMatches(_ matches: [TaskSnapshot], query: String) {
        let alert = NSAlert()
        if matches.isEmpty {
            alert.messageText = "No Thread ID Match"
            alert.informativeText = "No local thread id matched: \(query)"
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return
        }

        alert.messageText = "Multiple Thread Matches"
        alert.informativeText = matches.prefix(8).map { "\($0.threadId)  \(short($0.displayTitle, 36))" }.joined(separator: "\n")
        alert.addButton(withTitle: "Watch First")
        alert.addButton(withTitle: "Open First")
        alert.addButton(withTitle: "Cancel")
        let response = alert.runModal()
        guard let first = matches.first else { return }
        if response == .alertFirstButtonReturn {
            watchThread(first.threadId)
        } else if response == .alertSecondButtonReturn {
            openThread(first.threadId)
        }
    }

    private func matchThreadsById(_ query: String) -> [TaskSnapshot] {
        let threads = snapshot?.threads ?? []
        let exact = threads.filter { $0.threadId.lowercased() == query }
        if !exact.isEmpty { return exact }

        let prefix = threads.filter { $0.threadId.lowercased().hasPrefix(query) }
        if !prefix.isEmpty { return prefix }

        return threads.filter { $0.threadId.lowercased().contains(query) }
    }

    private func saveSettings(_ next: WatchConfig) {
        do {
            try saveConfig(next)
            config = next
            scheduleTimer()
            dashboard.showDashboard()
            renderDashboard()
            notify("Codex settings saved", body: "Resume prompt: \(next.resumePrompt)")
            refreshNow()
        } catch {
            notify("Codex settings failed", body: "\(error)")
        }
    }

    private func saveConfig(_ next: WatchConfig) throws {
        let url = configURL()
        var object: [String: Any] = [:]
        if let data = try? Data(contentsOf: url),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            object = parsed
        }
        object["pollIntervalSeconds"] = next.pollIntervalSeconds
        object["resumePrompt"] = next.resumePrompt
        object["resumeSpacingMinutes"] = next.resumeSpacingMinutes
        object["resetSafetyDelayMinutes"] = next.resetSafetyDelayMinutes
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private func scheduleTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(max(30, config.pollIntervalSeconds)), repeats: true) { [weak self] _ in
            self?.refreshNow()
        }
    }

    private func openThread(_ threadId: String) {
        if let url = URL(string: "codex://threads/\(threadId)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func runCommandAndRefresh(_ command: [String], notificationTitle: String) {
        runInBackground { [weak self] in
            guard let self else { return }
            do {
                _ = try self.runHelper(command)
                self.notify(notificationTitle, body: command.dropFirst().joined(separator: " "))
            } catch {
                self.notify("Codex helper failed", body: "\(error)")
            }
            DispatchQueue.main.async {
                self.refreshNow()
            }
        }
    }

    private func runOnce() throws -> OnceSnapshot {
        let data = try runHelper(["once", "--json"])
        return try decoder.decode(OnceSnapshot.self, from: data)
    }

    private func loadStatus() throws -> StatusSnapshot {
        let data = try runHelper(["status", "--json"])
        return try decoder.decode(StatusSnapshot.self, from: data)
    }

    private func runHelper(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", helperURL().path] + arguments + configArguments()
        process.currentDirectoryURL = toolRoot

        var environment = ProcessInfo.processInfo.environment
        let hermesBin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hermes/node/bin").path
        environment["PATH"] = "\(hermesBin):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let tmpDir = environment["TMPDIR"] ?? NSTemporaryDirectory()
        environment["TMPDIR"] = tmpDir
        environment["TMP"] = environment["TMP"] ?? tmpDir
        environment["TEMP"] = environment["TEMP"] ?? tmpDir
        environment["SQLITE_TMPDIR"] = environment["SQLITE_TMPDIR"] ?? tmpDir
        process.environment = environment

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        var stdoutData = Data()
        var stderrData = Data()
        let lock = NSLock()

        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            lock.lock()
            stdoutData.append(data)
            lock.unlock()
        }
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            lock.lock()
            stderrData.append(data)
            lock.unlock()
        }

        try process.run()
        let timeoutSeconds = helperTimeout(for: arguments)
        let timeoutAt = Date().addingTimeInterval(timeoutSeconds)
        while process.isRunning {
            if timeoutSeconds > 0, Date() > timeoutAt {
                process.terminate()
                Thread.sleep(forTimeInterval: 0.5)
                if process.isRunning {
                    process.interrupt()
                }
                throw RuntimeError("helper timed out: \(arguments.joined(separator: " "))")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        process.waitUntilExit()
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil

        let trailingOut = stdout.fileHandleForReading.readDataToEndOfFile()
        let trailingErr = stderr.fileHandleForReading.readDataToEndOfFile()
        lock.lock()
        stdoutData.append(trailingOut)
        stderrData.append(trailingErr)
        let out = stdoutData
        let err = stderrData
        lock.unlock()

        if process.terminationStatus != 0 {
            let message = String(data: err.isEmpty ? out : err, encoding: .utf8) ?? "helper exited \(process.terminationStatus)"
            throw RuntimeError(message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return out
    }

    private func helperTimeout(for arguments: [String]) -> TimeInterval {
        switch arguments.first {
        case "resume":
            return 0
        case "once":
            return 30 * 60
        default:
            return 25
        }
    }

    private func helperURL() -> URL {
        toolRoot.appendingPathComponent("bin/watcher.mjs")
    }

    private func configURL() -> URL {
        if let override = argument(after: "--config") {
            return URL(fileURLWithPath: expandHome(override))
        }
        return toolRoot.appendingPathComponent("config/config.json")
    }

    private func configArguments() -> [String] {
        ["--config", configURL().path]
    }

    private func loadConfig() -> WatchConfig {
        let url = configURL()
        if !FileManager.default.fileExists(atPath: url.path) {
            let example = toolRoot.appendingPathComponent("config/config.example.json")
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: example.path) {
                try? FileManager.default.copyItem(at: example, to: url)
            }
        }

        guard
            let data = try? Data(contentsOf: url),
            let parsed = try? JSONDecoder().decode(WatchConfig.self, from: data)
        else {
            return .fallback
        }
        return parsed
    }

    private func title(for quota: QuotaSnapshot?) -> String {
        guard let quota else { return "Codex ..." }
        if quota.source == "offline" {
            return "Codex offline"
        }
        if let remaining = quota.fiveHour?.remainingPercent {
            if remaining > 0 {
                return "Codex \(Int(remaining.rounded()))%"
            }
            if let reset = quota.fiveHour?.resetsAt, let date = isoDate(reset) {
                return "Codex wait \(clock(date))"
            }
            return "Codex 0%"
        }
        return "Codex \(quota.source ?? "status")"
    }

    private func notifyResumeResults(_ results: [OnceSnapshot.ResumeResult]) {
        for result in results {
            let status = result.status ?? "unknown"
            let key = "\(result.threadId)-\(status)-\(result.result ?? "")"
            guard !lastResultNotifications.contains(key) else { continue }
            lastResultNotifications.insert(key)
            notify("Codex resume \(status)", body: "\(result.threadId)\n\(result.result ?? "")")
        }
    }

    private func notify(_ title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = short(body, 160)
            let request = UNNotificationRequest(identifier: "codex-task-resumer-\(UUID().uuidString)", content: content, trigger: nil)
            center.add(request)
        }
    }
}

final class DashboardViewController: NSViewController {
    var onRefresh: (() -> Void)?
    var onAddByThreadId: (() -> Void)?
    var onOpenConfig: (() -> Void)?
    var onSaveSettings: ((WatchConfig) -> Void)?
    var onShowConfigFile: (() -> Void)?
    var onQuit: (() -> Void)?
    var onWatch: ((String) -> Void)?
    var onUnwatch: ((String) -> Void)?
    var onResume: ((String) -> Void)?
    var onCopy: ((String) -> Void)?
    var onOpenThread: ((String) -> Void)?

    private let root = NSStackView()
    private var mode: DashboardMode = .dashboard
    private var currentSnapshot: StatusSnapshot?
    private var currentIsRefreshing = false
    private var currentError: String?
    private var currentLatest: [TaskSnapshot] = []
    private var currentWatched: [TaskSnapshot] = []
    private var currentConfig = WatchConfig.fallback
    private weak var scrollView: NSScrollView?
    private let promptField = NSTextField()
    private let resetDelayField = NSTextField()
    private let spacingField = NSTextField()
    private let pollField = NSTextField()

    override func loadView() {
        view = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 560, height: 590))
        if let effect = view as? NSVisualEffectView {
            effect.material = .hudWindow
            effect.blendingMode = .behindWindow
            effect.state = .active
        }

        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        view.addSubview(scrollView)
        self.scrollView = scrollView

        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 7, left: 14, bottom: 12, right: 14)
        root.translatesAutoresizingMaskIntoConstraints = false

        let document = FlippedDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(root)
        scrollView.documentView = document

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            document.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),

            root.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            root.topAnchor.constraint(equalTo: document.topAnchor),
            root.bottomAnchor.constraint(equalTo: document.bottomAnchor)
        ])

        configureSettingsFields()
    }

    func render(snapshot: StatusSnapshot?, isRefreshing: Bool, error: String?, latest: [TaskSnapshot], watched: [TaskSnapshot], config: WatchConfig) {
        currentSnapshot = snapshot
        currentIsRefreshing = isRefreshing
        currentError = error
        currentLatest = latest
        currentWatched = watched
        currentConfig = config

        if mode == .settings {
            renderSettings(config)
            return
        }

        renderDashboard(snapshot: snapshot, isRefreshing: isRefreshing, error: error, latest: latest, watched: watched)
    }

    func showSettings(config: WatchConfig) {
        mode = .settings
        currentConfig = config
        populateSettingsFields(config)
        renderSettings(config)
    }

    func showDashboard() {
        mode = .dashboard
        renderDashboard(
            snapshot: currentSnapshot,
            isRefreshing: currentIsRefreshing,
            error: currentError,
            latest: currentLatest,
            watched: currentWatched
        )
    }

    private func renderDashboard(snapshot: StatusSnapshot?, isRefreshing: Bool, error: String?, latest: [TaskSnapshot], watched: [TaskSnapshot]) {
        clearRoot()

        root.addArrangedSubview(header(snapshot: snapshot, isRefreshing: isRefreshing))
        if let error, !error.isEmpty {
            root.addArrangedSubview(errorCard(error))
        }
        root.addArrangedSubview(quotaCard(snapshot?.quota))
        root.addArrangedSubview(taskCard(title: "Watched Tasks", subtitle: "\(watched.count) selected for auto resume", tasks: watched, empty: "No watched tasks yet", mode: .watched))
        root.addArrangedSubview(verticalSpacer(8))
        root.addArrangedSubview(quickWatchCard(latest))
        root.addArrangedSubview(verticalSpacer(16))
        root.addArrangedSubview(actionBar())
        finishRender()
    }

    private func renderSettings(_ config: WatchConfig) {
        clearRoot()

        root.addArrangedSubview(settingsHeader())
        root.addArrangedSubview(settingsCard(config))
        root.addArrangedSubview(verticalSpacer(10))
        root.addArrangedSubview(settingsActions(config))
        finishRender()
    }

    private func clearRoot() {
        for subview in root.arrangedSubviews {
            root.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
    }

    private func finishRender() {
        view.layoutSubtreeIfNeeded()
        guard let scrollView else { return }
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func populateSettingsFields(_ config: WatchConfig) {
        promptField.stringValue = config.resumePrompt
        resetDelayField.stringValue = "\(config.resetSafetyDelayMinutes)"
        spacingField.stringValue = "\(config.resumeSpacingMinutes)"
        pollField.stringValue = "\(config.pollIntervalSeconds)"
    }

    private func configureSettingsFields() {
        for field in [promptField, resetDelayField, spacingField, pollField] {
            field.isEditable = true
            field.isBordered = true
            field.bezelStyle = .roundedBezel
            field.font = .systemFont(ofSize: 12, weight: .regular)
            field.translatesAutoresizingMaskIntoConstraints = false
            field.heightAnchor.constraint(equalToConstant: 28).isActive = true
        }
        promptField.placeholderString = "继续任务"
        resetDelayField.placeholderString = "3"
        spacingField.placeholderString = "3"
        pollField.placeholderString = "300"
        promptField.widthAnchor.constraint(equalToConstant: 258).isActive = true
        resetDelayField.widthAnchor.constraint(equalToConstant: 92).isActive = true
        spacingField.widthAnchor.constraint(equalToConstant: 92).isActive = true
        pollField.widthAnchor.constraint(equalToConstant: 92).isActive = true
    }

    private func settingsHeader() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: 532).isActive = true

        row.addArrangedSubview(iconButton("chevron.left", tooltip: "Back") { [weak self] in self?.showDashboard() })

        let titleStack = NSStackView()
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 1
        titleStack.addArrangedSubview(label("Resume Settings", size: 15, weight: .semibold, color: .labelColor))
        titleStack.addArrangedSubview(label("Saved to config.json and applied immediately", size: 11, weight: .regular, color: .secondaryLabelColor))

        row.addArrangedSubview(titleStack)
        row.addArrangedSubview(NSView.spacer())
        row.addArrangedSubview(iconButton("doc.text.magnifyingglass", tooltip: "Show Config File") { [weak self] in self?.onShowConfigFile?() })
        return row
    }

    private func settingsCard(_ config: WatchConfig) -> NSView {
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 10
        content.addArrangedSubview(sectionHeader(symbol: "slider.horizontal.3", title: "Auto Resume", subtitle: "Only selected watched tasks"))
        content.addArrangedSubview(settingsRow(title: "Resume prompt", detail: "Prompt sent by codex exec resume", field: promptField))
        content.addArrangedSubview(settingsRow(title: "Resume after reset", detail: "Minutes to wait after quota reset", field: resetDelayField, suffix: "min"))
        content.addArrangedSubview(settingsRow(title: "Task spacing", detail: "Delay between watched resume jobs", field: spacingField, suffix: "min"))
        content.addArrangedSubview(settingsRow(title: "Refresh interval", detail: "Background quota/task polling cadence", field: pollField, suffix: "sec"))

        let note = label("Current prompt: \(short(config.resumePrompt, 52))", size: 11, weight: .regular, color: .tertiaryLabelColor)
        note.toolTip = config.resumePrompt
        content.addArrangedSubview(note)
        return card(content)
    }

    private func settingsRow(title: String, detail: String, field: NSTextField, suffix: String? = nil) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.widthAnchor.constraint(equalToConstant: 502).isActive = true

        let titleStack = NSStackView()
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 2
        titleStack.addArrangedSubview(label(title, size: 12, weight: .semibold, color: .labelColor))
        titleStack.addArrangedSubview(label(detail, size: 10, weight: .regular, color: .secondaryLabelColor))
        titleStack.widthAnchor.constraint(equalToConstant: 184).isActive = true

        row.addArrangedSubview(titleStack)
        row.addArrangedSubview(NSView.spacer())
        row.addArrangedSubview(field)
        if let suffix {
            let suffixLabel = label(suffix, size: 11, weight: .regular, color: .secondaryLabelColor)
            suffixLabel.widthAnchor.constraint(equalToConstant: 28).isActive = true
            row.addArrangedSubview(suffixLabel)
        }
        return row
    }

    private func settingsActions(_ config: WatchConfig) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: 532).isActive = true

        row.addArrangedSubview(textButton("Back", style: .secondary, width: 104) { [weak self] in self?.showDashboard() })
        row.addArrangedSubview(textButton("Show File", style: .secondary, width: 118) { [weak self] in self?.onShowConfigFile?() })
        row.addArrangedSubview(NSView.spacer())
        row.addArrangedSubview(textButton("Save Settings", style: .primary, width: 150) { [weak self] in
            guard let self else { return }
            let prompt = self.promptField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let next = WatchConfig(
                pollIntervalSeconds: max(30, intValue(self.pollField.stringValue, fallback: config.pollIntervalSeconds)),
                resumePrompt: prompt.isEmpty ? "继续任务" : prompt,
                resumeSpacingMinutes: max(0, intValue(self.spacingField.stringValue, fallback: config.resumeSpacingMinutes)),
                resetSafetyDelayMinutes: max(0, intValue(self.resetDelayField.stringValue, fallback: config.resetSafetyDelayMinutes))
            )
            self.onSaveSettings?(next)
        })

        let wrapper = RoundedView(color: NSColor.windowBackgroundColor.withAlphaComponent(0.62), radius: 0)
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.widthAnchor.constraint(equalToConstant: 560).isActive = true
        wrapper.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -14),
            row.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -8)
        ])
        return wrapper
    }

    private func header(snapshot: StatusSnapshot?, isRefreshing: Bool) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: 532).isActive = true

        let icon = AppIconView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 28).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 28).isActive = true

        let titleText = snapshot?.quota?.fiveHour?.remainingPercent.map { "Codex  \(Int($0.rounded()))%" } ?? "Codex"
        let title = label(titleText, size: 15, weight: .semibold, color: .labelColor)
        let dot = DotView(color: isRefreshing ? .systemOrange : quotaColor(snapshot?.quota))
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 8).isActive = true
        dot.heightAnchor.constraint(equalToConstant: 8).isActive = true
        let titleGroup = NSStackView(views: [title, dot])
        titleGroup.orientation = .horizontal
        titleGroup.alignment = .centerY
        titleGroup.spacing = 8

        row.addArrangedSubview(icon)
        row.addArrangedSubview(titleGroup)
        row.addArrangedSubview(NSView.spacer())
        let refresh = iconButton("arrow.clockwise", tooltip: isRefreshing ? "Refreshing" : "Refresh Now") { [weak self] in self?.onRefresh?() }
        refresh.isEnabled = !isRefreshing
        refresh.alphaValue = isRefreshing ? 0.45 : 1
        row.addArrangedSubview(refresh)
        row.addArrangedSubview(iconButton("gearshape", tooltip: "Settings") { [weak self] in self?.onOpenConfig?() })
        return row
    }

    private func quotaCard(_ quota: QuotaSnapshot?) -> NSView {
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 9

        content.addArrangedSubview(sectionHeader(symbol: "chart.pie", title: "Quota", subtitle: quotaResetText(quota)))

        let metrics = NSStackView()
        metrics.orientation = .horizontal
        metrics.alignment = .top
        metrics.spacing = 9
        metrics.distribution = .fillEqually
        metrics.addArrangedSubview(metric("5h", percent(quota?.fiveHour?.remainingPercent), "remaining", quota?.fiveHour?.remainingPercent, .systemGreen))
        metrics.addArrangedSubview(metric("Weekly", percent(quota?.weekly?.remainingPercent), percent(quota?.weekly?.remainingPercent), quota?.weekly?.remainingPercent, .systemBlue))
        metrics.addArrangedSubview(metric("Credits", creditsText(quota?.credits), creditsText(quota?.credits), nil, .secondaryLabelColor))
        content.addArrangedSubview(metrics)

        if let error = quota?.error, !error.isEmpty {
            let errorLabel = label(short(error, 90), size: 11, weight: .regular, color: .systemRed)
            errorLabel.toolTip = error
            content.addArrangedSubview(errorLabel)
        }

        return card(content)
    }

    private func quickWatchCard(_ tasks: [TaskSnapshot]) -> NSView {
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        content.addArrangedSubview(sectionHeader(symbol: "eye", title: "Quick Watch", subtitle: "View All (\(tasks.count))"))

        if tasks.isEmpty {
            content.addArrangedSubview(emptyLabel("No recent tasks"))
        } else {
            content.addArrangedSubview(listContainer(tasks, mode: .quick))
        }

        return card(content)
    }

    private func taskCard(title: String, subtitle: String, tasks: [TaskSnapshot], empty: String, mode: TaskRowMode) -> NSView {
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        let symbol = mode == .watched ? "binoculars" : "sparkles"
        content.addArrangedSubview(sectionHeader(symbol: symbol, title: title, subtitle: subtitle))

        if tasks.isEmpty {
            content.addArrangedSubview(emptyLabel(empty))
        } else {
            content.addArrangedSubview(listContainer(tasks, mode: mode))
        }

        return card(content)
    }

    private func actionBar() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 34
        row.translatesAutoresizingMaskIntoConstraints = false
        row.distribution = .equalSpacing

        row.addArrangedSubview(actionButton("arrow.clockwise", title: "Refresh", shortcut: "⌘R") { [weak self] in self?.onRefresh?() })
        row.addArrangedSubview(actionButton("plus.circle", title: "Add by Thread ID", shortcut: "⌘N") { [weak self] in self?.onAddByThreadId?() })
        row.addArrangedSubview(actionButton("slider.horizontal.3", title: "Settings", shortcut: "⌘,") { [weak self] in self?.onOpenConfig?() })
        row.addArrangedSubview(actionButton("power", title: "Quit", shortcut: "⌘Q") { [weak self] in self?.onQuit?() })
        let wrapper = RoundedView(color: NSColor.windowBackgroundColor.withAlphaComponent(0.62), radius: 0)
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        wrapper.widthAnchor.constraint(equalToConstant: 560).isActive = true
        wrapper.addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: 46),
            row.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -46),
            row.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -8)
        ])
        return wrapper
    }

    private func errorCard(_ error: String) -> NSView {
        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 4
        content.addArrangedSubview(label("Error", size: 13, weight: .semibold, color: .systemRed))
        let detail = label(short(error, 120), size: 12, weight: .regular, color: .secondaryLabelColor)
        detail.toolTip = error
        content.addArrangedSubview(detail)
        content.addArrangedSubview(textButton("Retry Now", style: .secondary, width: 96) { [weak self] in self?.onRefresh?() })
        return card(content)
    }

    private func sectionHeader(symbol: String, title: String, subtitle: String) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 9
        row.widthAnchor.constraint(equalToConstant: 502).isActive = true
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: title) ?? NSImage())
        icon.contentTintColor = .labelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 17).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 17).isActive = true
        row.addArrangedSubview(icon)
        row.addArrangedSubview(label(title, size: 14, weight: .semibold, color: .labelColor))
        row.addArrangedSubview(NSView.spacer())
        row.addArrangedSubview(label(subtitle, size: 11, weight: .regular, color: .secondaryLabelColor))
        return row
    }

    private func metric(_ name: String, _ value: String, _ detail: String, _ progress: Double?, _ color: NSColor) -> NSView {
        let box = RoundedView(color: NSColor.windowBackgroundColor.withAlphaComponent(0.74), radius: 8)
        box.translatesAutoresizingMaskIntoConstraints = false
        box.heightAnchor.constraint(equalToConstant: 72).isActive = true

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)

        let ring = ProgressRingView(progress: progress, color: color, centerText: progress == nil ? value : value.replacingOccurrences(of: "%", with: ""))
        ring.translatesAutoresizingMaskIntoConstraints = false
        ring.widthAnchor.constraint(equalToConstant: 50).isActive = true
        ring.heightAnchor.constraint(equalToConstant: 50).isActive = true

        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.addArrangedSubview(label(name, size: 13, weight: .semibold, color: .labelColor))
        textStack.addArrangedSubview(label(short(detail, 18), size: 11, weight: .regular, color: .secondaryLabelColor))

        stack.addArrangedSubview(ring)
        stack.addArrangedSubview(textStack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: box.centerYAnchor)
        ])
        return box
    }

    private func listContainer(_ tasks: [TaskSnapshot], mode: TaskRowMode) -> NSView {
        let container = RoundedView(color: NSColor.windowBackgroundColor.withAlphaComponent(0.68), radius: 7)
        container.translatesAutoresizingMaskIntoConstraints = false
        container.widthAnchor.constraint(equalToConstant: 502).isActive = true

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        for (index, task) in tasks.enumerated() {
            stack.addArrangedSubview(taskRow(task, mode: mode))
            if index < tasks.count - 1 {
                stack.addArrangedSubview(separator())
            }
        }

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return container
    }

    private func taskRow(_ task: TaskSnapshot, mode: TaskRowMode) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: 502).isActive = true
        row.heightAnchor.constraint(equalToConstant: 34).isActive = true

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(stack)

        let docIcon = NSImageView(image: NSImage(systemSymbolName: "doc.text", accessibilityDescription: "Task") ?? NSImage())
        docIcon.contentTintColor = .secondaryLabelColor
        docIcon.translatesAutoresizingMaskIntoConstraints = false
        docIcon.widthAnchor.constraint(equalToConstant: 15).isActive = true
        docIcon.heightAnchor.constraint(equalToConstant: 15).isActive = true

        let title = label(short(task.displayTitle, 36), size: 12, weight: .regular, color: .labelColor)
        title.toolTip = task.displayTitle
        title.widthAnchor.constraint(equalToConstant: 225).isActive = true
        let id = label(task.idFragment, size: 11, weight: .regular, color: .secondaryLabelColor)
        id.widthAnchor.constraint(equalToConstant: 64).isActive = true

        stack.addArrangedSubview(docIcon)
        stack.addArrangedSubview(title)
        stack.addArrangedSubview(NSView.spacer())
        stack.addArrangedSubview(id)

        let statusText = rowStatus(task, mode: mode)
        if !statusText.isEmpty {
            stack.addArrangedSubview(chip(statusText, color: statusColor(statusText)))
        }

        switch mode {
        case .quick:
            stack.addArrangedSubview(iconButton(task.isWatched ? "checkmark.circle" : "plus.circle", tooltip: task.isWatched ? "Already watching" : "Watch Thread") { [weak self] in
                guard !task.isWatched else { return }
                self?.onWatch?(task.threadId)
            })
        case .watched:
            stack.addArrangedSubview(iconButton("play.circle", tooltip: "Resume Now") { [weak self] in self?.onResume?(task.threadId) })
            stack.addArrangedSubview(iconButton("stop.circle", tooltip: "Stop Watching") { [weak self] in self?.onUnwatch?(task.threadId) })
        }

        stack.addArrangedSubview(iconButton("doc.on.doc", tooltip: "Copy Thread ID") { [weak self] in self?.onCopy?(task.threadId) })
        stack.addArrangedSubview(iconButton("arrow.up.right.square", tooltip: "Open in Codex") { [weak self] in self?.onOpenThread?(task.threadId) })

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 9),
            stack.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -9),
            stack.centerYAnchor.constraint(equalTo: row.centerYAnchor)
        ])
        return row
    }

    private func card(_ content: NSView) -> NSView {
        let container = RoundedView(color: NSColor.windowBackgroundColor.withAlphaComponent(0.72), radius: 8)
        container.translatesAutoresizingMaskIntoConstraints = false
        container.widthAnchor.constraint(equalToConstant: 532).isActive = true

        content.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10)
        ])
        return container
    }

    private func separator() -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        line.widthAnchor.constraint(equalToConstant: 502).isActive = true
        return line
    }

    private func rowStatus(_ task: TaskSnapshot, mode: TaskRowMode) -> String {
        if let goalStatus = task.goalStatus { return goalStatus }
        if task.isWatched, let watchState = task.watchState { return watchState }
        if mode == .quick { return task.recentActivity ?? "" }
        return task.watchState == "unwatched" ? "" : (task.watchState ?? "")
    }

    private func emptyLabel(_ value: String) -> NSView {
        label(value, size: 12, weight: .regular, color: .tertiaryLabelColor)
    }
}

enum TaskRowMode {
    case quick
    case watched
}

enum DashboardMode {
    case dashboard
    case settings
}

enum TextButtonStyle {
    case primary
    case secondary
}

final class CallbackButton: NSButton {
    var onClick: (() -> Void)?

    init(symbolName: String, tooltip: String, size: NSSize = NSSize(width: 24, height: 24), onClick: (() -> Void)? = nil) {
        self.onClick = onClick
        super.init(frame: .zero)
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)
        imagePosition = .imageOnly
        bezelStyle = .texturedRounded
        isBordered = false
        target = self
        action = #selector(tapped)
        toolTip = tooltip
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: size.width).isActive = true
        heightAnchor.constraint(equalToConstant: size.height).isActive = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func tapped() {
        onClick?()
    }
}

final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

final class CallbackTextButton: NSButton {
    var onClick: (() -> Void)?
    private let style: TextButtonStyle

    init(title: String, style: TextButtonStyle, width: CGFloat, onClick: (() -> Void)? = nil) {
        self.onClick = onClick
        self.style = style
        super.init(frame: .zero)
        self.title = title
        font = .systemFont(ofSize: 12, weight: style == .primary ? .semibold : .regular)
        bezelStyle = .rounded
        isBordered = true
        target = self
        action = #selector(tapped)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        if style == .primary {
            contentTintColor = .systemBlue
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func tapped() {
        onClick?()
    }
}

final class RoundedView: NSView {
    private let color: NSColor
    private let radius: CGFloat

    init(color: NSColor, radius: CGFloat) {
        self.color = color
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class DotView: NSView {
    private let color: NSColor

    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = 4.5
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class AppIconView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.labelColor.cgColor
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous

        let field = NSTextField(labelWithString: ">_")
        field.font = .monospacedSystemFont(ofSize: 13, weight: .bold)
        field.textColor = .windowBackgroundColor
        field.alignment = .center
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            field.centerXAnchor.constraint(equalTo: centerXAnchor),
            field.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -1)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class ProgressRingView: NSView {
    private let progress: Double?
    private let color: NSColor
    private let centerText: String

    init(progress: Double?, color: NSColor, centerText: String) {
        self.progress = progress
        self.color = color
        self.centerText = centerText
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let bounds = bounds.insetBy(dx: 5, dy: 5)
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let radius = min(bounds.width, bounds.height) / 2
        let lineWidth: CGFloat = 4

        let base = NSBezierPath()
        base.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        base.lineWidth = lineWidth
        NSColor.separatorColor.withAlphaComponent(0.6).setStroke()
        base.stroke()

        if let progress {
            let value = max(0, min(100, progress))
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - CGFloat(value / 100 * 360), clockwise: true)
            arc.lineCapStyle = .round
            arc.lineWidth = lineWidth
            color.setStroke()
            arc.stroke()
        }

        let text = centerText == "n/a" ? "?" : centerText
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.labelColor
        ]
        let size = text.size(withAttributes: attrs)
        text.draw(at: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2), withAttributes: attrs)
    }
}

func iconButton(_ symbol: String, tooltip: String, onClick: (() -> Void)? = nil) -> CallbackButton {
    CallbackButton(symbolName: symbol, tooltip: tooltip, onClick: onClick)
}

func textButton(_ title: String, style: TextButtonStyle, width: CGFloat, onClick: (() -> Void)? = nil) -> CallbackTextButton {
    CallbackTextButton(title: title, style: style, width: width, onClick: onClick)
}

func verticalSpacer(_ height: CGFloat) -> NSView {
    let view = NSView()
    view.translatesAutoresizingMaskIntoConstraints = false
    view.heightAnchor.constraint(equalToConstant: height).isActive = true
    return view
}

func actionButton(_ symbol: String, title: String, shortcut: String, onClick: (() -> Void)? = nil) -> NSView {
    let button = CallbackButton(symbolName: symbol, tooltip: title, size: NSSize(width: 34, height: 30), onClick: onClick)

    let titleLabel = label(title, size: 10, weight: .regular, color: .labelColor)
    titleLabel.alignment = .center
    let shortcutLabel = label(shortcut, size: 9, weight: .regular, color: .tertiaryLabelColor)
    shortcutLabel.alignment = .center

    let stack = NSStackView(views: [button, titleLabel, shortcutLabel])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 2
    return stack
}

func formLabel(_ text: String) -> NSTextField {
    label(text, size: 12, weight: .regular, color: .secondaryLabelColor)
}

func intValue(_ text: String, fallback: Int) -> Int {
    Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? fallback
}

func label(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = .systemFont(ofSize: size, weight: weight)
    field.textColor = color
    field.lineBreakMode = .byTruncatingTail
    field.maximumNumberOfLines = 1
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return field
}

func chip(_ text: String, color: NSColor) -> NSView {
    let view = RoundedView(color: color.withAlphaComponent(0.12), radius: 7)
    let field = label(text, size: 10, weight: .medium, color: color)
    field.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(field)
    NSLayoutConstraint.activate([
        field.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 7),
        field.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -7),
        field.topAnchor.constraint(equalTo: view.topAnchor, constant: 3),
        field.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -3)
    ])
    return view
}

func statusTitle(_ quota: QuotaSnapshot?) -> String {
    guard let quota else { return "Loading" }
    if quota.source == "offline" { return "Offline" }
    if let remaining = quota.fiveHour?.remainingPercent { return "\(Int(remaining.rounded()))% left" }
    return quota.source ?? "Online"
}

func quotaResetText(_ quota: QuotaSnapshot?) -> String {
    let reset = timeText(quota?.fiveHour?.resetsAt, fallback: quota?.fiveHour?.resetDescription)
    return reset == "unknown" ? (quota?.source ?? "loading") : "Resets in \(reset)"
}

func quotaColor(_ quota: QuotaSnapshot?) -> NSColor {
    guard let quota else { return .systemOrange }
    if quota.source == "offline" { return .systemRed }
    if let remaining = quota.fiveHour?.remainingPercent, remaining <= 5 { return .systemOrange }
    return .systemGreen
}

func statusColor(_ status: String) -> NSColor {
    switch status {
    case "running": return .systemBlue
    case "queued": return .systemPurple
    case "waiting": return .systemOrange
    case "succeeded": return .systemGreen
    case "failed", "rate_limited": return .systemRed
    case "blocked": return .systemPink
    case "usage_limited": return .systemOrange
    default: return .secondaryLabelColor
    }
}

extension NSView {
    static func spacer() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }
}

func runInBackground(_ work: @escaping () -> Void) {
    DispatchQueue.global(qos: .utility).async(execute: work)
}

func expandHome(_ value: String) -> String {
    if value == "~" { return FileManager.default.homeDirectoryForCurrentUser.path }
    if value.hasPrefix("~/") {
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(String(value.dropFirst(2))).path
    }
    return value
}

func argument(after flag: String) -> String? {
    let args = CommandLine.arguments
    guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else {
        return nil
    }
    return args[index + 1]
}

func percent(_ value: Double?) -> String {
    guard let value else { return "n/a" }
    return "\(Int(value.rounded()))%"
}

func creditsText(_ credits: Credits?) -> String {
    guard let credits else { return "n/a" }
    if credits.unlimited == true { return "∞" }
    if let remaining = credits.remaining { return "\(Int(remaining.rounded()))" }
    return "n/a"
}

func short(_ value: String, _ maxLength: Int) -> String {
    if value.count <= maxLength { return value }
    return String(value.prefix(max(0, maxLength - 1))) + "..."
}

func timeText(_ isoValue: String?, fallback: String?) -> String {
    if let isoValue, let date = isoDate(isoValue) {
        return DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
    }
    return fallback ?? "unknown"
}

func comparableDate(_ value: String?) -> Date? {
    guard let value else { return nil }
    return isoDate(value)
}

func clock(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm"
    return formatter.string(from: date)
}

func isoDate(_ value: String) -> Date? {
    ISO8601DateFormatter().date(from: value)
}

let app = NSApplication.shared
let delegate = CodexQuotaWatchApp()
app.delegate = delegate
app.run()
