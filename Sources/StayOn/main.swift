import AppKit
import IOKit
import IOKit.ps
import ServiceManagement

// Brightness control for the built-in display lives in a private framework.
private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
private let displayServices = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
private let getBrightness = dlsym(displayServices, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: GetBrightnessFn.self) }
private let setBrightness = dlsym(displayServices, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: SetBrightnessFn.self) }

private func builtinDisplay() -> CGDirectDisplayID? {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return nil }
    return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
}

private func lidClosed() -> Bool {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard root != 0 else { return false }
    defer { IOObjectRelease(root) }
    let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
    return value?.takeRetainedValue() as? Bool ?? false
}

/// Battery percentage, or nil when on AC power or there is no battery.
private func batteryPercentOnBattery() -> Int? {
    let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
    let sources = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
    for source in sources {
        guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
              d[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue,
              let percent = d[kIOPSCurrentCapacityKey] as? Int else { continue }
        return percent
    }
    return nil
}

/// True if Claude (desktop app or `claude` CLI), ChatGPT, or Antigravity is running.
private func assistantRunning() -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-xi", "claude|chatgpt|antigravity"]
    p.standardOutput = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return true }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let setupItem = NSMenuItem(title: "Set Up Passwordless Toggle…", action: #selector(runSetup), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleStartAtLogin), keyEquivalent: "")
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let dayItem = NSMenuItem(title: "Keep Awake for 24 Hours", action: #selector(keepAwakeForDay), keyEquivalent: "")
    private let indefiniteItem = NSMenuItem(title: "Keep Awake Indefinitely", action: #selector(keepAwakeIndefinitely), keyEquivalent: "")
    private let allowItem = NSMenuItem(title: "Allow Sleep", action: #selector(allowSleep), keyEquivalent: "")
    private let updateItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
    private let autoUpdateItem = NSMenuItem(title: "Update Automatically (Weekly)", action: #selector(toggleAutoUpdate), keyEquivalent: "")
    private lazy var updater = Updater(canRelaunch: { [weak self] in !lidClosed() && self?.savedBrightness == nil })
    private var updateTimer: Timer?
    private var timer: Timer?
    private var lidTimer: Timer?
    private var watchTimer: Timer?
    private var lidWasClosed = lidClosed()
    /// Brightness to restore when the lid reopens; set only while we have dimmed the display.
    private var savedBrightness: Float?

    private static let defaultDuration: TimeInterval = 24 * 60 * 60
    /// When sleep is re-allowed. Persisted so the countdown survives a relaunch or restart; nil when off or indefinite.
    private var awakeUntil: Date? {
        get { UserDefaults.standard.object(forKey: "awakeUntil") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "awakeUntil") }
    }
    private var awakeIndefinitely: Bool {
        get { UserDefaults.standard.bool(forKey: "awakeIndefinitely") }
        set { UserDefaults.standard.set(newValue, forKey: "awakeIndefinitely") }
    }
    /// Set after an expiry that could not turn sleep back on, to space out retries.
    private var nextExpiryAttempt: Date?

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.autoenablesItems = false
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        for item in [dayItem, indefiniteItem, allowItem] {
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        setupItem.target = self
        menu.addItem(setupItem)
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())
        let version = NSMenuItem(title: "StayOn \(Updater.currentVersion)", action: nil, keyEquivalent: "")
        version.isEnabled = false
        menu.addItem(version)
        for item in [updateItem, autoUpdateItem] {
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit StayOn", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(clicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        refresh()
        // Picks up changes made outside the app (e.g. from a terminal).
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in self?.refresh() }
        watchTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            self?.autoDisableIfNeeded()
            self?.refresh()
        }
        lidTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.checkLid() }

        if !passwordlessReady() && !UserDefaults.standard.bool(forKey: "setupDeclined") {
            offerSetup()
        }

        updateTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in self?.updater.checkIfDue() }
        updater.checkIfDue()
    }

    /// True if sudo runs our pmset command without a password. Re-applies the current value, so nothing changes.
    private func passwordlessReady() -> Bool {
        sudoPmset(sleepDisabled())
    }

    private func alert(_ title: String, _ text: String, buttons: [String]) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        buttons.forEach { alert.addButton(withTitle: $0) }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }

    /// First-launch prompt on a Mac that has no passwordless sudo rule yet.
    private func offerSetup() {
        let choice = alert("Finish setting up StayOn",
                           "StayOn turns sleep on and off with “sudo pmset -a disablesleep”. To do that without asking for "
                           + "your password each time, and to re-allow sleep automatically when the battery is low, it needs "
                           + "a one-time rule in sudoers that lets your account run exactly those two commands without a "
                           + "password.\n\nYou will be asked for an administrator password once.",
                           buttons: ["Set Up", "Not Now"])
        if choice == .alertFirstButtonReturn {
            runSetup()
        } else {
            UserDefaults.standard.set(true, forKey: "setupDeclined")
        }
    }

    /// Adds the sudoers rule as root: a drop-in file when sudoers includes sudoers.d, otherwise appended to
    /// /etc/sudoers. Either way the result is validated with visudo before it is installed.
    @objc private func runSetup() {
        let user = NSUserName()
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        guard !user.isEmpty, user.unicodeScalars.allSatisfy(safe.contains) else {
            _ = alert("Setup failed", "The account name “\(user)” can't be used in a sudoers rule.", buttons: ["OK"])
            return
        }
        let script = """
        #!/bin/sh
        set -e
        RULE='\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1'
        T=$(mktemp)
        trap 'rm -f "$T"' EXIT
        if grep -Eq '^[#@]includedir[[:space:]]+/(private/)?etc/sudoers\\.d' /etc/sudoers; then
            printf '%s\\n' "$RULE" > "$T"
            visudo -cf "$T"
            mkdir -p /private/etc/sudoers.d
            install -m 440 -o root -g wheel "$T" /private/etc/sudoers.d/stayon
        else
            cp /etc/sudoers "$T"
            printf '\\n%s\\n' "$RULE" >> "$T"
            visudo -cf "$T"
            install -m 440 -o root -g wheel "$T" /etc/sudoers
        fi

        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stayon-setup-\(UUID().uuidString).sh")
        defer { try? FileManager.default.removeItem(at: url) }
        guard (try? script.write(to: url, atomically: true, encoding: .utf8)) != nil else { return }
        let source = "do shell script \"/bin/sh \" & quoted form of \"\(url.path)\" with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)

        if passwordlessReady() {
            UserDefaults.standard.removeObject(forKey: "setupDeclined")
            _ = alert("StayOn is set up", "Click the cup to keep your Mac awake for 24 hours, and click again to allow sleep.", buttons: ["OK"])
        } else if (error?[NSAppleScript.errorNumber] as? Int) != -128 {  // -128: the password prompt was cancelled
            let detail = error?[NSAppleScript.errorMessage] as? String ?? "The rule was added but sudo still asks for a password."
            _ = alert("Setup failed", detail, buttons: ["OK"])
        }
    }

    /// With the lid closed, re-allows sleep when none of Claude, ChatGPT, or Antigravity is running or the battery drops below 10%.
    private func autoDisableIfNeeded() {
        guard lidClosed(), sleepDisabled() else { return }
        let lowBattery = batteryPercentOnBattery().map { $0 < 10 } ?? false
        let assistant = assistantRunning()
        guard lowBattery || !assistant else { return }
        NSLog("Re-allowing sleep: %@", lowBattery ? "battery below 10%" : "Claude, ChatGPT, and Antigravity are not running")
        setSleepDisabled(false, interactive: false)
    }

    /// While sleep is disabled, a closed lid leaves the display lit: dim it to zero and restore on open.
    private func checkLid() {
        let closed = lidClosed()
        guard closed != lidWasClosed else { return }
        lidWasClosed = closed
        guard let display = builtinDisplay() else { return }
        if closed {
            var current: Float = 0
            guard sleepDisabled(), getBrightness?(display, &current) == 0 else { return }
            savedBrightness = current
            let rc = setBrightness?(display, 0)
            NSLog("Lid closed: dimmed from %.2f (rc %d)", current, rc ?? -1)
        } else if let saved = savedBrightness {
            let rc = setBrightness?(display, saved)
            NSLog("Lid opened: restored to %.2f (rc %d)", saved, rc ?? -1)
            savedBrightness = nil
        }
    }

    /// Left click toggles; right click (or control-click) shows the menu.
    @objc private func clicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            setupItem.isHidden = passwordlessReady()
            loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
            refresh()
            let on = sleepDisabled()
            statusLine.title = statusText(on)
            dayItem.state = on && !awakeIndefinitely ? .on : .off
            indefiniteItem.state = on && awakeIndefinitely ? .on : .off
            allowItem.isHidden = !on
            updateItem.title = updater.pendingVersion.map { "Install Update \($0)…" } ?? "Check for Updates…"
            autoUpdateItem.state = updater.automatic ? .on : .off
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            toggle()
        }
    }

    /// Choosing this while already awake restarts the 24 hours.
    @objc private func keepAwakeForDay() { keepAwake(until: Date().addingTimeInterval(Self.defaultDuration)) }
    @objc private func keepAwakeIndefinitely() { keepAwake(until: nil) }

    @objc private func allowSleep() {
        setSleepDisabled(false, interactive: true)
        refresh()
    }

    /// nil means indefinitely. If sleep could not be disabled, refresh() clears what is stored here.
    private func keepAwake(until date: Date?) {
        if !sleepDisabled() { setSleepDisabled(true, interactive: true) }
        // Stored after the change: a refresh during the password prompt would clear it.
        awakeUntil = date
        awakeIndefinitely = date == nil
        nextExpiryAttempt = nil
        refresh()
    }

    @objc private func checkForUpdates() { updater.check(interactive: true) }

    @objc private func toggleAutoUpdate() {
        updater.automatic.toggle()
        updater.checkIfDue()
    }

    @objc private func toggleStartAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            _ = alert("Couldn't change Start at Login", error.localizedDescription, buttons: ["OK"])
        }
    }

    /// Reads the "SleepDisabled" row of `pmset -g`; no privileges needed.
    private func sleepDisabled() -> Bool { readSleepDisabled() ?? false }

    /// nil when pmset could not be read.
    private func readSleepDisabled() -> Bool? {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g"]
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        let out = String(data: data, encoding: .utf8) ?? ""
        for line in out.split(separator: "\n") where line.contains("SleepDisabled") {
            // The value is tab-separated from the name.
            return line.split(whereSeparator: \.isWhitespace).last == "1"
        }
        return false
    }

    /// Keeps the stored duration in step with the system setting and turns sleep back on once the time is up.
    private func enforceExpiry(_ on: Bool) -> Bool {
        guard on else {
            awakeUntil = nil
            awakeIndefinitely = false
            nextExpiryAttempt = nil
            return false
        }
        if awakeIndefinitely { return true }
        guard let until = awakeUntil else {
            // Turned on outside the app, or by a version without a time limit: the default applies from now.
            awakeUntil = Date().addingTimeInterval(Self.defaultDuration)
            return true
        }
        let now = Date()
        guard now >= until, now >= nextExpiryAttempt ?? .distantPast else { return true }
        // Without the sudoers rule this needs a password, so ask once and then retry quietly.
        let firstAttempt = nextExpiryAttempt == nil
        nextExpiryAttempt = now.addingTimeInterval(600)
        NSLog("Re-allowing sleep: time is up")
        setSleepDisabled(false, interactive: firstAttempt && !lidClosed())
        guard readSleepDisabled() == false else { return true }
        return enforceExpiry(false)
    }

    private func statusText(_ on: Bool) -> String {
        guard on else { return "Sleep allowed" }
        guard !awakeIndefinitely, let until = awakeUntil else { return "Sleep disabled indefinitely" }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return "Sleep disabled until \(formatter.string(from: until))"
    }

    private func refresh() {
        guard let current = readSleepDisabled() else { return }
        let on = enforceExpiry(current)
        guard let button = statusItem.button else { return }
        let label = statusText(on)
        let image = NSImage(systemSymbolName: on ? "cup.and.saucer.fill" : "cup.and.saucer",
                            accessibilityDescription: label)
        image?.isTemplate = true
        button.image = image
        button.toolTip = label
    }

    private func toggle() {
        if sleepDisabled() { allowSleep() } else { keepAwakeForDay() }
    }

    /// Runs `sudo -n pmset -a disablesleep 0|1`. -n never prompts, so this succeeds only with the sudoers rule.
    private func sudoPmset(_ on: Bool) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"]
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private func setSleepDisabled(_ on: Bool, interactive: Bool) {
        if !sudoPmset(on) && interactive {
            // No passwordless sudo rule: fall back to the system admin prompt.
            let source = "do shell script \"/usr/bin/pmset -a disablesleep \(on ? 1 : 0)\" with administrator privileges"
            var error: NSDictionary?
            NSAppleScript(source: source)?.executeAndReturnError(&error)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
