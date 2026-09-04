import Foundation
import Network

/// Watches connectivity and actively reconnects Wi-Fi (or a personal hotspot)
/// when it drops.
///
/// The operative recovery mechanisms are (1) power-cycling the Wi-Fi radio,
/// which makes macOS re-run auto-join against its preferred-networks list with
/// saved credentials — works for both regular Wi-Fi and a personal hotspot
/// without ever touching passwords — and (2) a periodic HTTP probe that both
/// detects dead links NWPath still reports as "satisfied" and generates
/// keep-alive traffic so a personal hotspot doesn't idle out. A direct
/// CoreWLAN associate to the remembered SSID is attempted opportunistically,
/// but only helps for a beaconing known network when location access is
/// granted (scan results are redacted without it).
final class NetworkGuard {
    enum Status: Equatable {
        case disabled
        case online(interface: String, ssid: String?)
        case offline
        /// Link is up (path satisfied) but probes show no internet, and the
        /// path isn't Wi-Fi so radio-cycling can't help.
        case noInternet
        case recovering(attempt: Int)
    }

    /// Called on the guard's private queue whenever status changes.
    var onStatusChange: ((Status) -> Void)?

    private let wifi: WiFiController
    private let queue = DispatchQueue(label: "com.salimhafid.stayon.netguard")
    private var monitor: NWPathMonitor?
    private var probeTimer: DispatchSourceTimer?

    private var enabled = false
    private var pathSatisfied = false
    private var pathUsesWiFi = false
    private var probeFailures = 0
    private var recoveryAttempt = 0
    private var recovering = false
    private var recoveryScheduled = false
    /// True between radio-off and the scheduled radio-on of a power cycle.
    private var midPowerCycle = false
    /// Bumped whenever pending recovery continuations should be invalidated.
    private var generation = 0

    private var status: Status = .disabled {
        didSet { if status != oldValue { onStatusChange?(status) } }
    }

    private let graceSeconds: TimeInterval = 5
    private let probeInterval: TimeInterval = 30

    /// Refuses redirects: a captive portal's 302 is itself proof the link is
    /// alive, and following it to a non-excepted http host would trip ATS and
    /// look like a dead link.
    private final class ProbeDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    private let probeSession = URLSession(configuration: .ephemeral,
                                          delegate: ProbeDelegate(),
                                          delegateQueue: nil)

    init(wifi: WiFiController) {
        self.wifi = wifi
    }

    func setEnabled(_ on: Bool) {
        queue.async { on ? self.start() : self.stop() }
    }

    /// Manual kick from the menu. Works even when the guard is off.
    func recoverNow() {
        queue.async {
            if self.enabled {
                self.recoveryAttempt = 0
                self.recovering = false
                self.beginRecovery(force: true)
            } else if self.wifi.wifiPowerOn {
                self.powerCycleRadio()
            } else {
                self.wifi.setPower(true)
            }
        }
    }

    /// Called on quit: if the process is about to die between radio-off and
    /// radio-on, restore power synchronously so Wi-Fi isn't left off forever.
    func restoreRadioIfMidCycle() {
        queue.sync {
            if midPowerCycle, wifi.setPower(true) {
                midPowerCycle = false
                Prefs.radioCycleStartedAt = nil
            }
        }
    }

    // MARK: - Lifecycle (guard queue only)

    private func start() {
        guard !enabled else { return }
        enabled = true

        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in self?.handlePath(path) }
        m.start(queue: queue)
        monitor = m

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + probeInterval, repeating: probeInterval, leeway: .seconds(5))
        t.setEventHandler { [weak self] in self?.probe() }
        t.resume()
        probeTimer = t
    }

    private func stop() {
        guard enabled else { return }
        enabled = false
        generation += 1
        monitor?.cancel()
        monitor = nil
        probeTimer?.cancel()
        probeTimer = nil
        recovering = false
        recoveryScheduled = false
        recoveryAttempt = 0
        probeFailures = 0
        Notifier.episodeEnded() // re-arm so a new outage after re-enable notifies
        status = .disabled
    }

    // MARK: - Path handling

    private func handlePath(_ path: NWPath) {
        guard enabled else { return }
        pathSatisfied = (path.status == .satisfied)
        pathUsesWiFi = pathSatisfied && path.usesInterfaceType(.wifi)

        if pathSatisfied {
            generation += 1 // invalidate pending recovery continuations
            recovering = false
            recoveryAttempt = 0
            probeFailures = 0

            let iface: String
            if path.usesInterfaceType(.wifi) { iface = "Wi-Fi" }
            else if path.usesInterfaceType(.wiredEthernet) { iface = "Ethernet" }
            else if path.usesInterfaceType(.cellular) { iface = "Cellular" }
            else { iface = "network" }

            var ssid: String?
            if path.usesInterfaceType(.wifi) {
                ssid = wifi.currentSSID()
                if let s = ssid { Prefs.rememberedSSID = s }
            }
            status = .online(interface: iface, ssid: ssid)
            Notifier.episodeEnded()
        } else if !recovering {
            status = .offline
            scheduleRecovery()
        }
    }

    /// NWPathMonitor only fires on path *changes*; after a recovery that ends
    /// with the path still satisfied no callback is guaranteed, so recompute.
    private func refreshStatusFromCurrentPath() {
        if let path = monitor?.currentPath {
            handlePath(path)
        }
    }

    /// Wait out a short grace period (transient roams) before intervening.
    private func scheduleRecovery() {
        guard enabled, !recoveryScheduled else { return }
        recoveryScheduled = true
        let gen = generation
        queue.asyncAfter(deadline: .now() + graceSeconds) { [weak self] in
            guard let self else { return }
            self.recoveryScheduled = false
            // gen check after clearing the flag, so a stale block can never
            // block future scheduling; stop()/satisfied bumps cancel it here.
            guard gen == self.generation, self.enabled, !self.pathSatisfied, !self.recovering else { return }
            self.beginRecovery()
        }
    }

    // MARK: - Recovery

    private func beginRecovery(force: Bool = false) {
        guard enabled, (force || !pathSatisfied) else { return }
        if SandboxMode.isSandboxed {
            // App Sandbox denies radio control — surface the outage instead.
            status = pathSatisfied ? .noInternet : .offline
            Notifier.notifyConnectionLost()
            return
        }
        recovering = true
        recoveryAttempt += 1
        generation += 1
        let gen = generation
        status = .recovering(attempt: recoveryAttempt)

        if !wifi.wifiPowerOn {
            wifi.setPower(true)
        } else {
            powerCycleRadio()
        }

        // Give auto-join time to work, then nudge toward the remembered
        // network if still down, then re-check after a backoff.
        queue.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, gen == self.generation else { return }
            if !self.pathSatisfied, let ssid = Prefs.rememberedSSID {
                self.wifi.associate(to: ssid)
            }
            self.queue.asyncAfter(deadline: .now() + self.backoffDelay()) { [weak self] in
                guard let self, gen == self.generation else { return }
                self.recovering = false
                if !self.pathSatisfied {
                    self.beginRecovery()
                } else {
                    self.refreshStatusFromCurrentPath()
                }
            }
        }
    }

    /// Radio off → on. The in-flight state is persisted so a crash/quit inside
    /// the 2s window can't leave the radio off forever: `restoreRadioIfMidCycle`
    /// heals a clean quit, and the launch-time check in AppDelegate heals a
    /// crash or SIGKILL.
    private func powerCycleRadio() {
        midPowerCycle = true
        Prefs.radioCycleStartedAt = Date()
        wifi.setPower(false)
        let wifi = self.wifi
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            // Not generation-guarded: once the radio is off it must always
            // come back on, even if this recovery got superseded. Flags are
            // cleared only on success — if power-on fails, the quit and
            // next-launch heals still know to retry.
            if wifi.setPower(true) {
                self?.midPowerCycle = false
                Prefs.radioCycleStartedAt = nil
            }
        }
    }

    /// 8s, 16s, 32s, then 60s between attempts.
    private func backoffDelay() -> TimeInterval {
        min(60, 8 * pow(2, Double(min(max(recoveryAttempt - 1, 0), 3))))
    }

    // MARK: - Liveness probe / hotspot keep-alive

    private var isOnlineStatus: Bool {
        if case .online = status { return true }
        return false
    }

    private func probe() {
        guard enabled, pathSatisfied, !recovering else { return }
        // Plain HTTP on purpose: a captive portal answering (or redirecting —
        // see ProbeDelegate) still proves the link is up, and the request
        // doubles as keep-alive traffic for personal hotspots.
        var request = URLRequest(url: URL(string: "http://captive.apple.com/hotspot-detect.html")!)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        probeSession.dataTask(with: request) { [weak self] _, _, error in
            guard let self else { return }
            self.queue.async {
                guard self.enabled else { return }
                // An ATS rejection can only happen after a server answered.
                let atsBlocked = (error as? URLError)?.code == .appTransportSecurityRequiresSecureConnection
                if error != nil, !atsBlocked {
                    self.probeFailures += 1
                    if self.probeFailures >= 2, self.pathSatisfied, !self.recovering {
                        self.probeFailures = 0
                        if self.pathUsesWiFi {
                            // Dead link behind a live Wi-Fi association —
                            // bounce the radio so auto-join can pick something
                            // better (e.g. the hotspot).
                            self.beginRecovery(force: true)
                        } else {
                            // Radio-cycling can't fix a dead Ethernet/other
                            // path; just surface the outage.
                            self.status = .noInternet
                        }
                    }
                } else {
                    self.probeFailures = 0
                    if self.pathSatisfied, !self.recovering, !self.isOnlineStatus {
                        self.refreshStatusFromCurrentPath()
                    }
                }
            }
        }.resume()
    }
}
