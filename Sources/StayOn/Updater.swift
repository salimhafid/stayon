import AppKit
import Security

/// Checks GitHub Releases for a newer StayOn, verifies its signature, and installs it in place.
final class Updater {
    struct Release {
        let version: String
        let notes: String
        let zip: URL
    }

    enum UpdateError: LocalizedError {
        case message(String)
        case cancelled
        var errorDescription: String? {
            if case .message(let text) = self { return text }
            return nil
        }
    }

    static let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"

    private static let feed = URL(string: "https://api.github.com/repos/salimhafid/stayon/releases/latest")!
    private static let checkInterval: TimeInterval = 7 * 24 * 60 * 60
    /// Only a Developer ID build of this app from this team is ever installed.
    private static let requirement = """
        identifier "com.salimhafid.StayOn" and anchor apple generic \
        and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists \
        and certificate leaf[subject.OU] = "8FKP6A38FJ"
        """

    private let defaults = UserDefaults.standard
    private var busy = false
    /// False while relaunching would be disruptive, e.g. the lid is closed. Only holds back automatic installs.
    private let canRelaunch: () -> Bool
    /// A newer version that an automatic check found but could not install without an administrator password.
    private(set) var pendingVersion: String?

    init(canRelaunch: @escaping () -> Bool) {
        self.canRelaunch = canRelaunch
        defaults.register(defaults: ["autoUpdate": true])
    }

    var automatic: Bool {
        get { defaults.bool(forKey: "autoUpdate") }
        set { defaults.set(newValue, forKey: "autoUpdate") }
    }

    // MARK: Checking

    /// Called at launch and hourly; does something once a week.
    func checkIfDue() {
        guard automatic, !busy, canRelaunch() else { return }
        if let last = defaults.object(forKey: "lastUpdateCheck") as? Date {
            let age = Date().timeIntervalSince(last)
            guard age < 0 || age >= Self.checkInterval else { return }
        }
        check(interactive: false)
    }

    func check(interactive: Bool) {
        guard !busy else { return }
        busy = true
        fetchLatest { [self] result in
            switch result {
            case .failure(let error):
                busy = false
                report(error, interactive: interactive)
            case .success(let release):
                guard let release, Self.isVersion(release.version, newerThan: Self.currentVersion) else {
                    busy = false
                    pendingVersion = nil
                    markChecked()
                    if interactive {
                        _ = Self.alert("StayOn is up to date", "Version \(Self.currentVersion) is the latest.", buttons: ["OK"])
                    }
                    return
                }
                if interactive {
                    let choice = Self.alert("StayOn \(release.version) is available",
                                            "You have \(Self.currentVersion).\n\n\(release.notes.prefix(600))",
                                            buttons: ["Install and Relaunch", "Later"])
                    guard choice == .alertFirstButtonReturn else {
                        busy = false
                        markChecked()
                        return
                    }
                } else if !Self.writableInstall {
                    // Never raise a password prompt unasked; offer the update in the menu instead.
                    busy = false
                    pendingVersion = release.version
                    markChecked()
                    return
                }
                downloadAndInstall(release, interactive: interactive)
            }
        }
    }

    private func markChecked() {
        defaults.set(Date(), forKey: "lastUpdateCheck")
    }

    private func report(_ error: Error, interactive: Bool) {
        if case UpdateError.cancelled = error { return }
        NSLog("Update failed: %@", error.localizedDescription)
        if interactive {
            _ = Self.alert("Couldn't update StayOn", error.localizedDescription, buttons: ["OK"])
        }
    }

    /// Calls back on the main queue; nil when the repository has no installable release.
    private func fetchLatest(_ done: @escaping (Result<Release?, Error>) -> Void) {
        var request = URLRequest(url: Self.feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("StayOn", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, response, error in
            let result = Result<Release?, Error> {
                if let error { throw error }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 404 { return nil }
                guard status == 200, let data else {
                    throw UpdateError.message("GitHub returned status \(status).")
                }
                return try Self.parse(data)
            }
            DispatchQueue.main.async { done(result) }
        }.resume()
    }

    static func parse(_ data: Data) throws -> Release? {
        struct Payload: Decodable {
            struct Asset: Decodable {
                let name: String
                let browser_download_url: URL
            }
            let tag_name: String
            let body: String?
            let assets: [Asset]
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard let asset = payload.assets.first(where: { $0.name.hasPrefix("StayOn") && $0.name.hasSuffix(".zip") }) else {
            return nil
        }
        let version = payload.tag_name.hasPrefix("v") ? String(payload.tag_name.dropFirst()) : payload.tag_name
        return Release(version: version, notes: payload.body ?? "", zip: asset.browser_download_url)
    }

    /// Compares dotted numeric versions, so 1.10 is newer than 1.9 and 1.0 equals 1.0.0.
    static func isVersion(_ a: String, newerThan b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    // MARK: Installing

    private static var writableInstall: Bool {
        let app = Bundle.main.bundleURL
        let fm = FileManager.default
        return fm.isWritableFile(atPath: app.path) && fm.isWritableFile(atPath: app.deletingLastPathComponent().path)
    }

    private func downloadAndInstall(_ release: Release, interactive: Bool) {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("stayon-update-\(UUID().uuidString)")
        URLSession.shared.downloadTask(with: release.zip) { [self] file, response, error in
            // The download is deleted when this handler returns, so unpack and verify it here.
            let result = Result<URL, Error> {
                if let error { throw error }
                guard (response as? HTTPURLResponse)?.statusCode == 200, let file else {
                    throw UpdateError.message("The download failed.")
                }
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                try Self.run("/usr/bin/ditto", ["-x", "-k", file.path, work.path])
                let app = work.appendingPathComponent("StayOn.app")
                try Self.verify(app, version: release.version)
                return app
            }
            DispatchQueue.main.async { [self] in
                defer {
                    busy = false
                    try? FileManager.default.removeItem(at: work)
                }
                do {
                    let app = try result.get()
                    // The lid may have closed during the download; the next hourly check tries again.
                    guard interactive || canRelaunch() else { return }
                    try Self.install(app)
                    markChecked()
                    Self.relaunch()
                } catch {
                    if !interactive { markChecked() }
                    report(error, interactive: interactive)
                }
            }
        }.resume()
    }

    /// Throws unless the app is an intact Developer ID build of StayOn with the version the release claims.
    static func verify(_ app: URL, version: String) throws {
        var code: SecStaticCode?
        var rule: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule else {
            throw UpdateError.message("The download is not a valid copy of StayOn.")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCheckValidity(code, flags, rule) == errSecSuccess else {
            throw UpdateError.message("The download isn't signed by StayOn's developer, so it was not installed.")
        }
        // Read the plist directly: Bundle caches by path.
        let plist = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard plist?["CFBundleShortVersionString"] as? String == version else {
            throw UpdateError.message("The download's version doesn't match the release.")
        }
    }

    /// Copies next to the installed app, then swaps by rename, putting the old copy back if the swap fails.
    private static func install(_ new: URL) throws {
        let target = Bundle.main.bundleURL
        guard !target.path.contains("/AppTranslocation/") else {
            throw UpdateError.message("Move StayOn to the Applications folder, open it from there, and try again.")
        }
        let script = """
            set -e
            DIR=$(dirname "$2"); NEW="$DIR/.StayOn.new.app"; OLD="$DIR/.StayOn.old.app"
            rm -rf "$NEW" "$OLD"
            trap 'rm -rf "$NEW"' EXIT
            ditto "$1" "$NEW"
            if [ "$(id -u)" = 0 ]; then chown -R "$3" "$NEW"; fi
            mv "$2" "$OLD"
            mv "$NEW" "$2" || { mv "$OLD" "$2"; exit 1; }
            rm -rf "$OLD" || true
            """
        let args = ["-c", script, "stayon-update", new.path, target.path, String(getuid())]
        if writableInstall {
            try run("/bin/sh", args)
            return
        }
        let command = (["/bin/sh"] + args).map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        let literal = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var error: NSDictionary?
        NSAppleScript(source: "do shell script \"\(literal)\" with administrator privileges")?.executeAndReturnError(&error)
        if let error {
            if error[NSAppleScript.errorNumber] as? Int == -128 { throw UpdateError.cancelled }
            throw UpdateError.message(error[NSAppleScript.errorMessage] as? String ?? "The new version could not be installed.")
        }
    }

    private static func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; open \"$2\"", "stayon-relaunch",
                       String(getpid()), Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }

    private static func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw UpdateError.message(text.isEmpty ? "The new version could not be installed." : text)
        }
    }

    private static func alert(_ title: String, _ text: String, buttons: [String]) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        buttons.forEach { alert.addButton(withTitle: $0) }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }
}
