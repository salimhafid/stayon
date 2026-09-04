import Foundation

/// UserDefaults-backed settings. Thread-safe (UserDefaults is).
enum Prefs {
    private static let d = UserDefaults.standard

    /// Legacy always-on toggle, superseded by sessions. Read once during
    /// migration (see `sessionMigrated`) so existing installs stay awake.
    static var keepAwake: Bool {
        get { d.object(forKey: "keepAwake") as? Bool ?? true }
        set { d.set(newValue, forKey: "keepAwake") }
    }

    /// One-time migration flag from the always-on toggle to sessions.
    static var sessionMigrated: Bool {
        get { d.bool(forKey: "sessionMigrated") }
        set { d.set(newValue, forKey: "sessionMigrated") }
    }

    /// Serialized active session ("indefinite" | "until:<epoch>" | "app:<id>|<name>").
    static var savedSession: String? {
        get { d.string(forKey: "savedSession") }
        set { d.set(newValue, forKey: "savedSession") }
    }

    /// Also prevent the display from sleeping. Defaults to off.
    static var keepDisplayAwake: Bool {
        get { d.bool(forKey: "keepDisplayAwake") }
        set { d.set(newValue, forKey: "keepDisplayAwake") }
    }

    /// Watch connectivity and auto-reconnect Wi-Fi/hotspot. Defaults to on.
    static var networkGuard: Bool {
        get { d.object(forKey: "networkGuard") as? Bool ?? true }
        set { d.set(newValue, forKey: "networkGuard") }
    }

    /// Last SSID we were connected to (Wi-Fi or personal hotspot).
    static var rememberedSSID: String? {
        get { d.string(forKey: "rememberedSSID") }
        set { d.set(newValue, forKey: "rememberedSSID") }
    }

    /// Set while a Wi-Fi power-cycle is in flight. If the process dies inside
    /// the radio-off window this survives, and the next launch turns the radio
    /// back on instead of leaving it off forever. Stored as a timestamp so a
    /// stale flag from long ago can't override a deliberate Wi-Fi-off.
    static var radioCycleStartedAt: Date? {
        get { d.object(forKey: "radioCycleStartedAt") as? Date }
        set { d.set(newValue, forKey: "radioCycleStartedAt") }
    }
}
