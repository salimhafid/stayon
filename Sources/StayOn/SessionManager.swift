import AppKit

/// Amphetamine-style keep-awake sessions: exactly one at a time, each with an
/// end condition. Runs entirely on the main thread.
final class SessionManager {
    enum Kind: Equatable {
        case indefinite
        case until(Date)
        case whileApp(bundleID: String, name: String)
        case whileDownloading(path: String)
    }

    private(set) var current: Kind?
    /// Called on main whenever a session starts or ends.
    var onChange: (() -> Void)?

    private let power: PowerManager
    private var pollTimer: Timer?
    private var downloadLastSize: Int64 = -1
    private var downloadLastGrowth = Date()
    private var downloadEverSeen = false
    private var downloadMissingSince: Date?
    /// Disabled by the -startSession test hook so scripted runs can't leave
    /// phantom sessions on disk for the next real launch.
    var persistenceEnabled = true

    /// A download is considered finished when its file stops growing this long.
    /// (Hidden override via `defaults` / launch arg for testing — launch args
    /// surface as strings, hence the parse.)
    private let downloadStallSeconds: TimeInterval = {
        if let v = UserDefaults.standard.object(forKey: "downloadStallSeconds") {
            if let d = v as? TimeInterval { return d }
            if let s = v as? String, let d = TimeInterval(s) { return d }
        }
        return 90
    }()
    /// How long to wait for a picked download that hasn't started yet.
    private let downloadAppearSeconds: TimeInterval = 180

    init(power: PowerManager) {
        self.power = power
    }

    func start(_ kind: Kind) {
        stopTimer()
        current = kind
        power.setKeepAwake(true)
        power.setKeepDisplayAwake(Prefs.keepDisplayAwake)

        switch kind {
        case .indefinite:
            break
        case .until(let date):
            schedulePoll(interval: 1) { [weak self] in
                if Date() >= date { self?.end() }
            }
        case .whileApp(let bundleID, _):
            schedulePoll(interval: 3) { [weak self] in
                let running = NSWorkspace.shared.runningApplications
                    .contains { $0.bundleIdentifier == bundleID }
                if !running { self?.end() }
            }
        case .whileDownloading(let path):
            downloadLastSize = -1
            downloadEverSeen = false
            downloadLastGrowth = Date()
            downloadMissingSince = nil
            schedulePoll(interval: 5) { [weak self] in self?.checkDownload(path) }
        }
        persist()
        onChange?()
    }

    func end() {
        stopTimer()
        current = nil
        power.setKeepAwake(false)
        power.setKeepDisplayAwake(false)
        persist()
        onChange?()
    }

    /// Re-apply the display assertion when the Quick Setting flips mid-session.
    func displayPrefChanged() {
        guard current != nil else { return }
        power.setKeepDisplayAwake(Prefs.keepDisplayAwake)
    }

    var statusText: String {
        switch current {
        case .none:
            return "No session — normal sleep"
        case .indefinite:
            return "Session: keeping Mac awake indefinitely"
        case .until(let date):
            let f = DateFormatter()
            f.timeStyle = .short
            f.dateStyle = .none
            return "Session: awake until \(f.string(from: date))"
        case .whileApp(_, let name):
            return "Session: awake while \(name) is running"
        case .whileDownloading(let path):
            return "Session: awake while \((path as NSString).lastPathComponent) downloads"
        }
    }

    // MARK: - Persistence across relaunch

    private func persist() {
        guard persistenceEnabled else { return }
        switch current {
        case .none:
            Prefs.savedSession = nil
        case .indefinite:
            Prefs.savedSession = "indefinite"
        case .until(let d):
            Prefs.savedSession = "until:\(d.timeIntervalSince1970)"
        case .whileApp(let id, let name):
            Prefs.savedSession = "app:\(id)|\(name)"
        case .whileDownloading:
            // The sandboxed build's file grant doesn't outlive the process.
            Prefs.savedSession = nil
        }
    }

    func restoreSavedSession() {
        guard let saved = Prefs.savedSession else { return }
        if saved == "indefinite" {
            start(.indefinite)
        } else if saved.hasPrefix("until:"), let t = TimeInterval(saved.dropFirst("until:".count)) {
            let date = Date(timeIntervalSince1970: t)
            if date > Date() { start(.until(date)) } else { Prefs.savedSession = nil }
        } else if saved.hasPrefix("app:") {
            let parts = saved.dropFirst("app:".count).split(separator: "|", maxSplits: 1)
            guard let id = parts.first.map(String.init), !id.isEmpty else {
                Prefs.savedSession = nil
                return
            }
            let name = parts.count > 1 ? String(parts[1]) : id
            let running = NSWorkspace.shared.runningApplications
                .contains { $0.bundleIdentifier == id }
            if running { start(.whileApp(bundleID: id, name: name)) } else { Prefs.savedSession = nil }
        } else {
            Prefs.savedSession = nil
        }
    }

    // MARK: - Internals

    private func schedulePoll(interval: TimeInterval, _ check: @escaping () -> Void) {
        let t = Timer(timeInterval: interval, repeats: true) { _ in check() }
        // .common so polls keep firing while the status menu is open
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    private func stopTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func checkDownload(_ path: String) {
        // Stat off-main: a dead network volume must not beachball the app.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let total = Self.downloadFootprint(path)
            DispatchQueue.main.async { self?.processDownloadFootprint(total) }
        }
    }

    /// Combined on-disk size of the download: the picked path plus the
    /// in-progress siblings browsers use next to it. Safari's ".download"
    /// artifact is a package DIRECTORY whose inode size never changes, so
    /// directories are summed recursively. Returns -1 when nothing exists.
    private static func downloadFootprint(_ path: String) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = -1
        for p in [path, path + ".crdownload", path + ".download", path + ".part"] {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &isDir) else { continue }
            var size: Int64 = 0
            if isDir.boolValue {
                if let enumerator = fm.enumerator(atPath: p) {
                    while let sub = enumerator.nextObject() as? String {
                        let subPath = (p as NSString).appendingPathComponent(sub)
                        size += (try? fm.attributesOfItem(atPath: subPath))?[.size] as? Int64 ?? 0
                    }
                }
            } else {
                size = (try? fm.attributesOfItem(atPath: p))?[.size] as? Int64 ?? 0
            }
            total = max(0, total) + size
        }
        return total
    }

    private func processDownloadFootprint(_ total: Int64) {
        guard case .whileDownloading? = current else { return } // session changed meanwhile
        let now = Date()
        if total >= 0 {
            downloadEverSeen = true
            downloadMissingSince = nil
            if total != downloadLastSize {
                // Any change counts as activity — including shrinking, which
                // happens when a failed download restarts from zero.
                downloadLastSize = total
                downloadLastGrowth = now
            } else if now.timeIntervalSince(downloadLastGrowth) > downloadStallSeconds {
                end() // stopped changing — download finished (or abandoned)
            }
        } else if downloadEverSeen {
            // Usually finished-and-renamed — but Chrome also deletes its
            // .crdownload briefly on a failed download before a retry, so
            // give the file a grace period to reappear.
            if let missing = downloadMissingSince {
                if now.timeIntervalSince(missing) > 30 { end() }
            } else {
                downloadMissingSince = now
            }
        } else if now.timeIntervalSince(downloadLastGrowth) > downloadAppearSeconds {
            end() // never appeared
        }
    }
}
