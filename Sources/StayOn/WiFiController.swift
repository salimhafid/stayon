import Foundation
import CoreWLAN
import CoreLocation

/// Wraps CoreWLAN for power control, SSID reading, and association.
/// SSID access is location-gated on modern macOS, so this also owns a
/// CLLocationManager (for the permission prompt) and an `ipconfig` fallback.
final class WiFiController: NSObject, CLLocationManagerDelegate {
    private let client = CWWiFiClient.shared()
    private let location = CLLocationManager()

    override init() {
        super.init()
        location.delegate = self
    }

    var interface: CWInterface? { client.interface() }
    var interfaceName: String { interface?.interfaceName ?? "en0" }
    var wifiPowerOn: Bool { interface?.powerOn() ?? false }

    /// Without location access, SSIDs come back nil/redacted and directed
    /// scans return nothing — so anything SSID-based is pointless.
    var locationAuthorized: Bool {
        return location.authorizationStatus == .authorizedAlways
    }

    /// SSID (and scan results) are redacted unless the app has location access.
    func requestLocationForSSID() {
        if location.authorizationStatus == .notDetermined {
            location.requestWhenInUseAuthorization()
        }
    }

    /// Returns whether the radio state was actually set — callers that manage
    /// the mid-cycle heal flags must not clear them on failure. Centrally
    /// gated off under App Sandbox, where CoreWLAN denies it (-3930), so no
    /// stray path (crash heal, manual reconnect) ever attempts it there.
    @discardableResult
    func setPower(_ on: Bool) -> Bool {
        guard !SandboxMode.isSandboxed else { return false }
        guard let iface = interface else {
            NSLog("StayOn: setPower(%@) skipped — no Wi-Fi interface", on ? "on" : "off")
            return false
        }
        do {
            try iface.setPower(on)
            return true
        } catch {
            NSLog("StayOn: setPower(%@) failed: %@", on ? "on" : "off", String(describing: error))
            return false
        }
    }

    func currentSSID() -> String? {
        if let ssid = interface?.ssid(), !ssid.isEmpty { return ssid }
        return ssidViaIpconfig()
    }

    /// `ipconfig getsummary` still reports the SSID when CoreWLAN redacts it.
    /// Not available under App Sandbox (the subprocess exits non-zero there).
    private func ssidViaIpconfig() -> String? {
        guard !SandboxMode.isSandboxed else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/ipconfig")
        p.arguments = ["getsummary", interfaceName]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        p.waitUntilExit()
        guard let data = try? out.fileHandleForReading.readToEnd(),
              let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("SSID : ") {
                let ssid = String(t.dropFirst("SSID : ".count)).trimmingCharacters(in: .whitespaces)
                // Recent macOS redacts here too for location-unauthorized
                // processes; never remember the literal placeholder.
                if ssid.isEmpty || ssid == "<redacted>" { return nil }
                return ssid
            }
        }
        return nil
    }

    /// Opportunistic direct association to a remembered network. Only useful
    /// when location is authorized (directed scans return empty otherwise) and
    /// the network is actually beaconing — an idle iPhone hotspot is not, and
    /// WPA-Personal joins need a passphrase this app can't read from the
    /// System keychain. The power-cycle auto-join path is the real recovery
    /// mechanism; this is a best-effort extra that logs instead of pretending.
    func associate(to ssid: String) {
        guard locationAuthorized else {
            NSLog("StayOn: skipping direct associate — no location permission, scan results are redacted")
            return
        }
        guard let iface = interface else { return }
        do {
            let networks = try iface.scanForNetworks(withName: ssid)
            guard let network = networks.first else {
                NSLog("StayOn: directed scan found no network named '%@' (not beaconing / out of range)", ssid)
                return
            }
            try iface.associate(to: network, password: nil)
            NSLog("StayOn: direct associate to '%@' succeeded", ssid)
        } catch {
            NSLog("StayOn: direct associate to '%@' failed: %@", ssid, String(describing: error))
        }
    }
}
