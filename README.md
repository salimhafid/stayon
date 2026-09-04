# StayOn

Menu bar app that keeps your Mac awake and keeps it connected to Wi-Fi or a
personal hotspot.

## What it does

- **Keep Mac Awake** — holds an IOKit `PreventUserIdleSystemSleep` assertion
  (like `caffeinate -i`). Optional second toggle also keeps the display awake.
- **Keep Network Connected** — watches connectivity with `NWPathMonitor`.
  Whenever you're online over Wi-Fi it remembers the SSID (regular network or
  personal hotspot — whichever you're on). If the connection drops for more
  than ~5s it power-cycles the Wi-Fi radio so macOS re-runs auto-join with
  saved credentials, retrying with backoff (8s → 60s) until back online.
  A direct re-association to the remembered SSID is also attempted when
  location access is granted and the network is beaconing.
- A tiny HTTP probe to `captive.apple.com` every 30s detects dead links that
  still look "connected", and doubles as keep-alive traffic so a personal
  hotspot doesn't idle out. A dead link behind live Wi-Fi triggers a radio
  bounce (so auto-join can fail over to e.g. your hotspot); a dead link behind
  Ethernet is just reported as "connected, but no internet" — bouncing the
  radio can't fix that.
- If the app ever dies mid radio power-cycle, a persisted flag makes the next
  launch (and clean quits / SIGTERM) turn the radio back on, so Wi-Fi can
  never be left stuck off.

## Build & install

```bash
./build.sh --install
```

Builds with SwiftPM (no Xcode project), assembles `dist/StayOn.app`, ad-hoc
signs it, installs to `/Applications` (falls back to `~/Applications`), and
launches it.

## Mac App Store build

```bash
xcodebuild -project StayOn.xcodeproj -scheme StayOn -configuration Release \
  -archivePath dist/StayOn.xcarchive archive -allowProvisioningUpdates
xcodebuild -exportArchive -archivePath dist/StayOn.xcarchive -exportPath dist/mas \
  -exportOptionsPlist Config/ExportOptions.plist -allowProvisioningUpdates
```

Produces `dist/mas/StayOn.pkg` — Apple Distribution signed, Mac App Store
provisioning profile embedded, sandboxed. Upload with Transporter (or Xcode
Organizer) after creating the app record in App Store Connect.

**The sandboxed build cannot radio-cycle Wi-Fi** (App Sandbox denies
`CWInterface.setPower`, CoreWLAN -3930 — verified empirically; no entitlement
exists for it). The code detects the sandbox at runtime and switches to
notification mode: outage detection + a notification that one-clicks into
Wi-Fi Settings, keep-awake and the hotspot keep-alive probe unchanged. The
direct build from `build.sh` keeps full self-healing.

## Notes

- On first launch macOS may ask for **Location** access — that's only so the
  app can read the Wi-Fi network *name* (Apple gates SSID access behind
  location). If you decline, everything still works; the app falls back to
  `ipconfig getsummary` for the name.
- "Keep Mac Awake" prevents idle sleep. Closing the lid still sleeps the
  machine (that's a hardware-level policy) unless you're on power with an
  external display.
- "Launch at Login" uses `SMAppService`; it appears under
  System Settings → General → Login Items.
- Each rebuild is re-signed ad-hoc, so macOS may re-ask for Location access
  after you rebuild.
