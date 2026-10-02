import AppKit
import IOKit
import IOKit.ps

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

/// True if the Claude desktop app or a `claude` CLI process is running.
private func claudeRunning() -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    p.arguments = ["-xi", "claude"]
    p.standardOutput = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return true }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private var timer: Timer?
    private var lidTimer: Timer?
    private var watchTimer: Timer?
    private var lidWasClosed = lidClosed()
    /// Brightness to restore when the lid reopens; set only while we have dimmed the display.
    private var savedBrightness: Float?

    func applicationDidFinishLaunching(_ notification: Notification) {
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
    }

    /// With the lid closed, re-allows sleep when Claude is no longer running or the battery drops below 10%.
    private func autoDisableIfNeeded() {
        guard lidClosed(), sleepDisabled() else { return }
        let lowBattery = batteryPercentOnBattery().map { $0 < 10 } ?? false
        let claude = claudeRunning()
        guard lowBattery || !claude else { return }
        NSLog("Re-allowing sleep: %@", lowBattery ? "battery below 10%" : "Claude is not running")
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
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            toggle()
        }
    }

    /// Reads the "SleepDisabled" row of `pmset -g`; no privileges needed.
    private func sleepDisabled() -> Bool {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g"]
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(data: data, encoding: .utf8) ?? ""
        for line in out.split(separator: "\n") where line.contains("SleepDisabled") {
            // The value is tab-separated from the name.
            return line.split(whereSeparator: \.isWhitespace).last == "1"
        }
        return false
    }

    private func refresh() {
        let on = sleepDisabled()
        guard let button = statusItem.button else { return }
        let label = on ? "Sleep disabled" : "Sleep allowed"
        let image = NSImage(systemSymbolName: on ? "cup.and.saucer.fill" : "cup.and.saucer",
                            accessibilityDescription: label)
        image?.isTemplate = true
        button.image = image
        button.toolTip = label
    }

    private func toggle() {
        setSleepDisabled(!sleepDisabled(), interactive: true)
        refresh()
    }

    private func setSleepDisabled(_ on: Bool, interactive: Bool) {
        let value = on ? "1" : "0"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        // -n: never prompt; succeeds only if sudoers allows pmset without a password.
        p.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", value]
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 && interactive {
            // No passwordless sudo rule: fall back to the system admin prompt.
            let source = "do shell script \"/usr/bin/pmset -a disablesleep \(value)\" with administrator privileges"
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
