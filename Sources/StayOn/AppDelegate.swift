import AppKit
import ServiceManagement
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let power = PowerManager()
    private let wifi = WiFiController()
    private var netGuard: NetworkGuard!
    private var sessions: SessionManager!
    private var lastNetStatus: NetworkGuard.Status = .disabled
    private var activityToken: NSObjectProtocol?
    private var sigtermSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Opt out of App Nap so monitoring timers aren't throttled.
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.background, .suddenTerminationDisabled],
            reason: "StayOn monitors network connectivity")

        // Heal a crash/kill that happened mid Wi-Fi power-cycle: the radio
        // would otherwise be left administratively off forever. Bounded to
        // recent cycles — a stale flag from days ago must not override a
        // deliberate Wi-Fi-off.
        if let started = Prefs.radioCycleStartedAt {
            if Date().timeIntervalSince(started) < 600 {
                if wifi.setPower(true) { Prefs.radioCycleStartedAt = nil }
            } else {
                Prefs.radioCycleStartedAt = nil
            }
        }

        // pkill/SIGTERM doesn't run applicationWillTerminate on its own —
        // route it through terminate so the radio-restore path always runs.
        signal(SIGTERM, SIG_IGN)
        let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigterm.setEventHandler { NSApp.terminate(nil) }
        sigterm.resume()
        sigtermSource = sigterm

        netGuard = NetworkGuard(wifi: wifi)
        netGuard.onStatusChange = { [weak self] newStatus in
            DispatchQueue.main.async {
                self?.lastNetStatus = newStatus
                self?.refreshIcon()
            }
        }

        sessions = SessionManager(power: power)
        sessions.onChange = { [weak self] in self?.refreshIcon() }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        // No permanent statusItem.menu: a plain left-click toggles StayOn,
        // right-click (or control-click) opens the menu. The menu is attached
        // just-in-time in showMenu() and detached again in menuDidClose(_:).
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "StayOn — click to toggle, right-click for menu"
        }

        // Sessions replace the old always-on toggle; migrate once so existing
        // installs keep their awake-by-default behavior. Fresh installs are
        // opt-in (keepAwake defaulted true when unset, so require an explicit
        // stored value to distinguish a real legacy install).
        if !Prefs.sessionMigrated {
            Prefs.sessionMigrated = true
            if UserDefaults.standard.object(forKey: "keepAwake") != nil, Prefs.keepAwake {
                sessions.start(.indefinite)
            }
        } else {
            sessions.restoreSavedSession()
        }

        netGuard.setEnabled(Prefs.networkGuard)
        wifi.requestLocationForSSID()
        if SandboxMode.isSandboxed {
            UNUserNotificationCenter.current().delegate = self
            Notifier.requestAuthorizationIfNeeded()
        }
        refreshIcon()

        // Screenshot aid: pop the menu open shortly after launch so marketing
        // captures can be taken headlessly. No effect in normal launches.
        if ProcessInfo.processInfo.environment["STAYON_SHOW_MENU"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.showMenu()
            }
        }

        // Test hook: `StayOn -startSession "seconds:10"` etc.
        if let spec = UserDefaults.standard.string(forKey: "startSession") {
            applyTestSessionSpec(spec)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        power.releaseAll()
        netGuard.restoreRadioIfMidCycle()
        netGuard.setEnabled(false)
    }

    // MARK: - Notifications (sandboxed build)

    // Clicking an outage notification jumps straight to Wi-Fi settings.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        openWiFiSettings()
        completionHandler()
    }

    // Without this, a notification arriving while StayOn is frontmost (e.g.
    // right after the user clicked a previous one) is silently dropped.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    private func openWiFiSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Status item click handling

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        // Only an unmodified left-click toggles; everything else (right-click,
        // control-click, keyboard/VoiceOver, programmatic) opens the menu.
        let wantsToggle = event?.type == .leftMouseUp
            && !(event?.modifierFlags.contains(.control) ?? false)
        if wantsToggle {
            if sessions.current != nil { sessions.end() } else { sessions.start(.indefinite) }
        } else {
            showMenu()
        }
    }

    private func showMenu() {
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
    }

    func menuDidClose(_ menu: NSMenu) {
        // Detach on the next runloop turn so an orphaned mouseUp from the
        // menu-dismiss gesture can't slip through to the toggle action.
        DispatchQueue.main.async { [weak self] in self?.statusItem.menu = nil }
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        // Status lines (nil action → auto-disabled)
        menu.addItem(NSMenuItem(title: sessions.statusText, action: nil, keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: networkStatusText(), action: nil, keyEquivalent: ""))
        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: "Start Session:", action: nil, keyEquivalent: ""))
        menu.addItem(item("Indefinitely", #selector(startIndefinite), key: "i"))
        menu.addItem(submenu("Minutes", minutesMenu()))
        menu.addItem(submenu("Hours", hoursMenu()))
        menu.addItem(item("Until…", #selector(startUntil)))
        menu.addItem(submenu("While App Is Running", runningAppsMenu()))
        menu.addItem(item("While File Is Downloading…", #selector(startWhileDownloading), key: "f"))
        if sessions.current != nil {
            menu.addItem(item("End Session", #selector(endSession), key: "e"))
        }
        menu.addItem(.separator())

        let quick = NSMenu()
        quick.addItem(toggleItem("Also Keep Display Awake", on: Prefs.keepDisplayAwake, action: #selector(toggleDisplay)))
        quick.addItem(toggleItem("Keep Network Connected", on: Prefs.networkGuard, action: #selector(toggleGuard)))
        quick.addItem(toggleItem("Launch at Login", on: isLoginItemEnabled, action: #selector(toggleLoginItem)))
        menu.addItem(submenu("Quick Settings", quick))

        if let ssid = Prefs.rememberedSSID {
            menu.addItem(NSMenuItem(title: "Remembered network: \(ssid)", action: nil, keyEquivalent: ""))
        }
        if SandboxMode.isSandboxed {
            menu.addItem(item("Open Wi-Fi Settings…", #selector(openWiFiSettingsAction), key: "r"))
        } else {
            menu.addItem(item("Reconnect Wi-Fi Now", #selector(reconnectNow), key: "r"))
        }
        menu.addItem(.separator())

        menu.addItem(item("About StayOn", #selector(showAbout)))
        let support = NSMenu()
        support.addItem(item("Email Feedback…", #selector(emailFeedback)))
        support.addItem(item("StayOn Website", #selector(openWebsite)))
        menu.addItem(submenu("Feedback & Support", support))
        menu.addItem(.separator())

        menu.addItem(item("Quit StayOn", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = self
        return it
    }

    private func toggleItem(_ title: String, on: Bool, action: Selector) -> NSMenuItem {
        let it = item(title, action)
        it.state = on ? .on : .off
        return it
    }

    private func submenu(_ title: String, _ sub: NSMenu) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.submenu = sub
        return it
    }

    private func minutesMenu() -> NSMenu {
        let m = NSMenu()
        for n in [5, 10, 15, 30, 45] {
            let it = item("\(n) Minutes", #selector(startTimed(_:)))
            it.tag = n
            m.addItem(it)
        }
        return m
    }

    private func hoursMenu() -> NSMenu {
        let m = NSMenu()
        for n in [1, 2, 3, 4, 6, 8, 12] {
            let it = item(n == 1 ? "1 Hour" : "\(n) Hours", #selector(startTimed(_:)))
            it.tag = n * 60
            m.addItem(it)
        }
        return m
    }

    private func runningAppsMenu() -> NSMenu {
        let m = NSMenu()
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
        if apps.isEmpty {
            m.addItem(NSMenuItem(title: "No Apps Running", action: nil, keyEquivalent: ""))
        }
        for app in apps {
            guard let id = app.bundleIdentifier, let name = app.localizedName else { continue }
            let it = item(name, #selector(startWhileApp(_:)))
            it.representedObject = ["id": id, "name": name]
            m.addItem(it)
        }
        return m
    }

    private func networkStatusText() -> String {
        switch lastNetStatus {
        case .disabled:
            return "Network guard: off"
        case .offline:
            return "Network: offline"
        case .noInternet:
            return "Network: connected, but no internet"
        case .recovering(let attempt):
            return "Network: reconnecting (attempt \(attempt))…"
        case .online(let iface, let ssid):
            if let ssid { return "Network: online — \(iface) (\(ssid))" }
            return "Network: online — \(iface)"
        }
    }

    // MARK: - Icon

    private func refreshIcon() {
        let active = sessions.current != nil
        let symbol = active ? "sun.max.fill" : "sun.max"

        var tip = active ? "StayOn: active" : "StayOn: off"
        switch lastNetStatus {
        case .offline, .noInternet, .recovering:
            tip += " — network trouble"
        default:
            break
        }
        tip += "\nClick to toggle, right-click for menu"

        let axDesc = active ? "StayOn: session active" : "StayOn: off"
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: axDesc) {
            image.isTemplate = true
            statusItem.button?.image = image
            statusItem.button?.title = ""
        } else {
            statusItem.button?.image = nil
            statusItem.button?.title = "☀"
        }
        statusItem.button?.toolTip = tip
    }

    // MARK: - Session actions

    @objc private func startIndefinite() {
        sessions.start(.indefinite)
    }

    @objc private func startTimed(_ sender: NSMenuItem) {
        sessions.start(.until(Date().addingTimeInterval(TimeInterval(sender.tag) * 60)))
    }

    private var modalActive = false

    @objc private func startUntil() {
        guard !modalActive else { return }
        modalActive = true
        defer { modalActive = false }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Keep Mac awake until…"
        alert.informativeText = "Pick a time. If it's earlier than now, the session runs until that time tomorrow."
        alert.addButton(withTitle: "Start Session")
        alert.addButton(withTitle: "Cancel")
        let picker = NSDatePicker(frame: NSRect(x: 0, y: 0, width: 100, height: 26))
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = .hourMinute
        picker.dateValue = Date().addingTimeInterval(3600)
        alert.accessoryView = picker
        alert.window.initialFirstResponder = picker
        if alert.runModal() == .alertFirstButtonReturn {
            // Only the picked hour:minute matters — the next occurrence of
            // that wall-clock time handles "tomorrow", DST, and stray seconds.
            let comps = Calendar.current.dateComponents([.hour, .minute], from: picker.dateValue)
            if let end = Calendar.current.nextDate(after: Date(), matching: comps, matchingPolicy: .nextTime) {
                sessions.start(.until(end))
            }
        }
    }

    @objc private func startWhileApp(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: String],
              let id = info["id"], let name = info["name"] else { return }
        sessions.start(.whileApp(bundleID: id, name: name))
    }

    @objc private func startWhileDownloading() {
        guard !modalActive else { return }
        modalActive = true
        defer { modalActive = false }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.message = "Choose the downloading file (picking the in-progress file, e.g. .crdownload or .download, works best)"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: realHomeDirectory() + "/Downloads", isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url {
            sessions.start(.whileDownloading(path: url.path))
        }
    }

    /// Under App Sandbox, NSHomeDirectory() is the container — resolve the
    /// real home so the download picker opens in the user's actual ~/Downloads.
    private func realHomeDirectory() -> String {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return String(cString: dir)
        }
        return NSHomeDirectory()
    }

    @objc private func endSession() {
        sessions.end()
    }

    private func applyTestSessionSpec(_ spec: String) {
        sessions.persistenceEnabled = false
        if spec == "indefinite" {
            sessions.start(.indefinite)
        } else if spec.hasPrefix("seconds:"), let s = TimeInterval(spec.dropFirst("seconds:".count)) {
            sessions.start(.until(Date().addingTimeInterval(s)))
        } else if spec.hasPrefix("app:") {
            let id = String(spec.dropFirst("app:".count))
            sessions.start(.whileApp(bundleID: id, name: id))
        } else if spec.hasPrefix("download:") {
            sessions.start(.whileDownloading(path: String(spec.dropFirst("download:".count))))
        }
    }

    // MARK: - Quick Settings actions

    @objc private func toggleDisplay() {
        Prefs.keepDisplayAwake.toggle()
        sessions.displayPrefChanged()
        refreshIcon()
    }

    @objc private func toggleGuard() {
        Prefs.networkGuard.toggle()
        netGuard.setEnabled(Prefs.networkGuard)
        if !Prefs.networkGuard { lastNetStatus = .disabled }
        refreshIcon()
    }

    private var isLoginItemEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @objc private func toggleLoginItem() {
        do {
            if isLoginItemEnabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("StayOn: launch-at-login toggle failed: \(error)")
        }
    }

    // MARK: - Network actions

    @objc private func reconnectNow() {
        netGuard.recoverNow()
    }

    @objc private func openWiFiSettingsAction() {
        openWiFiSettings()
    }

    // MARK: - About & support

    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc private func emailFeedback() {
        if let url = URL(string: "mailto:feedback@mabbles.org?subject=StayOn%20Feedback") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openWebsite() {
        if let url = URL(string: "https://mabbles.org/stayon/") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
