# StayOn

A macOS menu bar utility that keeps the Mac awake with the lid closed.

- **Left click** the coffee cup to keep the Mac awake for 24 hours (`pmset -a disablesleep 1`); click again to allow sleep (filled cup = sleep disabled, outline = sleep allowed). After 24 hours sleep is re-allowed automatically.
- **Right click** for Keep Awake Indefinitely, the time remaining, Start at Login, updates, the passwordless setup, and Quit.
- Sleep disabled outside the app (e.g. from a terminal) gets the same 24-hour limit from when StayOn notices it. The limit applies while StayOn is running; if it passes while StayOn is quit, sleep is re-allowed at the next launch.
- While sleep is disabled, closing the lid dims the built-in display to zero; opening it restores the previous brightness.
- Every 10 minutes, if the lid is closed and either none of Claude, ChatGPT, or Antigravity is running or the battery is below 10% (on battery power), sleep is re-allowed.

## Requirements

Toggling runs `sudo -n /usr/bin/pmset -a disablesleep 0|1`, so sudoers needs a passwordless rule for exactly those two commands:

```
<user> ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1
```

On first launch without that rule, StayOn offers to add it (one admin password prompt). It writes `/private/etc/sudoers.d/stayon` when sudoers includes that folder, otherwise appends the rule to `/etc/sudoers`, validating with `visudo` first. The same setup is available later from the right-click menu.

Without the rule, a manual toggle falls back to the macOS admin prompt and the automatic re-allow does nothing.

Because it needs root via `sudo` and a private framework (`DisplayServices`) for brightness, the app cannot run inside the App Sandbox.

## Updates

StayOn checks this repository's latest GitHub release once a week and installs it if it is newer, then relaunches. Turn this off with **Update Automatically (Weekly)**, or check at any time with **Check for Updates…**. An update is installed only if it is signed with StayOn's Developer ID. Automatic installs wait until the lid is open, and never ask for a password: if one is needed, the menu shows **Install Update** instead.

## Build

```
./build.sh            # builds dist/StayOn.app
./build.sh --install  # also installs to /Applications and launches
```

## Release

Raise the version and build number in `Resources/Info.plist` and the Xcode project, commit, and push. Then:

```
./release.sh            # signed, notarized zip in dist/release
./release.sh --publish  # also creates the GitHub release that installed copies update from
```
