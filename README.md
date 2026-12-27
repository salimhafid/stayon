# StayOn

A macOS menu bar utility that keeps the Mac awake with the lid closed.

- **Left click** the coffee cup to toggle `pmset -a disablesleep` (filled cup = sleep disabled, outline = sleep allowed).
- **Right click** for Start at Login, the passwordless setup, and Quit.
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

## Build

```
./build.sh            # builds dist/StayOn.app
./build.sh --install  # also installs to /Applications and launches
```
