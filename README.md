# ServerHealth

A glance-only macOS desktop widget for this machine's health: CPU, memory, internal and
direct-attached storage, AppleRAID state, SoC and NVMe temperatures, and the 10GbE link.

Borderless, transparent card on the desktop, one notch above the desktop picture window (and so
still behind every ordinary window), plus a `server.rack` icon in the menu bar. No Dock icon.

## Requirements

- macOS 14 or newer, Apple Silicon.
- Command Line Tools (`swiftc`). No Xcode project, no third-party packages.
- `/opt/homebrew/bin/smartctl` (smartmontools) for the NVMe temperature probe, with
  passwordless sudo for it. See [The one privilege](#the-one-privilege).

## Install

```sh
./install.sh
```

That builds `dist/ServerHealth.app`, copies it to `~/Applications/ServerHealth.app`, writes
`~/Library/LaunchAgents/com.winson.serverhealth.plist` and loads it. It starts at login and is
restarted if it crashes; logs go to `~/Library/Logs/ServerHealth.log`.

To run it once without installing it as a login item:

```sh
./build.sh
open dist/ServerHealth.app
```

## Uninstall

```sh
launchctl bootout gui/$UID/com.winson.serverhealth
rm -f ~/Library/LaunchAgents/com.winson.serverhealth.plist
rm -rf ~/Applications/ServerHealth.app
```

## Moving the widget

Drag the card anywhere on the desktop. The position is saved in the `com.winson.serverhealth`
defaults domain and restored at the next launch. On first launch it sits 24 points from the
bottom-right corner of the main screen.

## Menu bar

Click the `server.rack` icon for `Restart collectors` (re-runs every probe) and `Quit`.

## The one privilege

The NVMe temperature probe runs `sudo -n /opt/homebrew/bin/smartctl -A /dev/diskX` for each
drive. It needs a passwordless sudo rule, otherwise drives show no temperatures and the card
shows a `drives:` error in amber. Add one line to `/etc/sudoers.d/smartctl`:

```
%admin ALL=(ALL) NOPASSWD: /opt/homebrew/bin/smartctl
```

Nothing else in the app needs root. SoC sensors are read through IOHID, which needs no
privilege, and CPU, memory, storage, RAID and network state come from public APIs and
`diskutil` / `ifconfig`.

## Command line

```sh
dist/ServerHealth.app/Contents/MacOS/ServerHealth --dump              # one full probe pass as JSON
dist/ServerHealth.app/Contents/MacOS/ServerHealth --render card.png   # the card as a 2x PNG
```

`--dump` and `--render` never open a window. Both run every probe once, so they take about two
seconds (the NVMe probe dominates).

## What it reads

| Section | Source |
| --- | --- |
| CPU | `host_statistics(HOST_CPU_LOAD_INFO)` tick deltas, `getloadavg` |
| Memory | `host_statistics64(HOST_VM_INFO64)`, `hw.memsize`, `vm.swapusage`, memory-pressure sysctl |
| Storage | `volumeAvailableCapacityForImportantUsageKey` / `volumeTotalCapacityKey` for `/` and `/Volumes/Data` |
| RAID | `diskutil appleRAID list` (no root) |
| SoC temps | IOHID `PMU tdieN`, `NAND CH0 temp`, `gas gauge battery` (no root) |
| NVMe temps | `sudo -n smartctl -A /dev/diskX` for each drive listed by `system_profiler SPNVMeDataType` |
| Network | `sysctl NET_RT_IFLIST2` counters for `en7`, `ifconfig en7` for link speed and address |

Every external command runs with a hard deadline (10 s per `smartctl`, 5 s for `diskutil`,
`ifconfig`, `system_profiler`). A probe that times out reports itself in amber and keeps its
previous values; it never blocks the card.
