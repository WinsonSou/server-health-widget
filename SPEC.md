# Server health desktop widget — design (owner: lead; do not redesign)

Goal: a glance-only panel sitting on the macOS desktop showing this machine's health as a
server: CPU, memory, internal + direct-attached storage usage, RAID health, component
temperatures (SoC + NVMe), and the 10GbE link.

No third-party deps, no Xcode project, no app sandbox. One `swiftc` build script.

## Verified environment facts (already probed, do not re-derive)

- macOS 27.2.1 (Darwin 27.2.0), arm64, MacBook Pro Mac16,5, M4 Max, 128 GB.
- Internal SSD: `disk0`, APFS container `disk3`, `/` = `/dev/disk3s1s1`, 2 TB.
- Direct attached: ACASIS TB504 Pro (USB4, 80 Gb/s) with 6 NVMe drives
  `disk4 disk5 disk6 disk7 disk8 disk9` (Samsung MZ1LB3T8HMLA 3.84 TB each).
- Apple RAID: mirrors `M1` (disk8+disk9), `M2` (disk6+disk7), `M3` (disk4+disk5),
  all `Online`, striped into set `Data` (11.5 TB) mounted at `/Volumes/Data`
  (`/dev/disk11s1`). `diskutil appleRAID list` works without root.
- 10GbE: `en7`, port name "Thunderbolt Ethernet Slot 0", `media: autoselect (10Gbase-T <full-duplex>)`,
  `status: active`, `inet 10.100.5.10`.
- `sudo -n true` succeeds (`(ALL) NOPASSWD: ALL`). smartctl is installed at
  `/opt/homebrew/bin/smartctl` and reads all above drives as root:
  `sudo -n /opt/homebrew/bin/smartctl -A /dev/disk4` gives
  `Temperature:` (composite) plus `Temperature Sensor 1/2/3:`. `disk0` gives composite only.
- SoC sensors are readable **without root** through IOHID (prototype in `/tmp/hid.c`, proven
  working). Service names include `PMU tdie1..tdie11` (die temps), `PMU tdev3..tdev8`,
  `PMU tcal`, `NAND CH0 temp` (internal SSD NAND), `gas gauge battery`. There is no fan sensor
  on this platform; fan RPM is explicitly out of scope.

## Data model (this shape, no other)

```swift
struct Snapshot {
  var cpuPercent: Double          // aggregate, 0...100
  var cpuHistory: [Double]        // last 60 one-second samples
  var load: [Double]              // 1/5/15 min
  var mem: Mem                    // usedGB, totalGB, compressedGB, swapUsedGB, pressure:String?
  var volumes: [Volume]           // local writable volumes: "/" (Internal) and "/Volumes/Data" (DAS)
  var raid: [RaidSet]             // name, kind, status, membersOnline, membersTotal
  var soc: SoC                    // dies:[(String, Double)], maxDie, nandTemp, batteryTemp
  var drives: [Drive]             // bsd, model, composite, sensors:[Double], smartOK:Bool
  var net: Net                    // iface, up:Bool, linkMbps:Int?, ipv4:String?, rxBps:Double, txBps:Double
  var updated: Date
  var probeErrors: [String]       // "<probe>: <message>", cleared on next success
}
struct Volume { var name: String; var mount: String; var usedBytes: Int64; var totalBytes: Int64 }
struct RaidSet { var name: String; var kind: String; var status: String; var online: Int; var total: Int }
struct SoC { var dies: [(String, Double)]; var nand: Double?; var battery: Double? }
struct Drive { var bsd: String; var model: String; var composite: Double?; var sensors: [Double]; var smartOK: Bool }
struct Net { var iface: String; var up: Bool; var linkMbps: Int?; var ipv4: String?; var rxBps: Double; var txBps: Double }
```

Collectors run on one serial `DispatchQueue`, each on its own cadence, writing into a single
`Snapshot` guarded by a lock-free publish (write whole struct, hand it to the main actor).
Model as a table, not scattered timers:

```swift
struct Probe { let name: String; let interval: TimeInterval; let run: (inout Snapshot) throws -> Void }
```

Cadences: `cpu/load/mem` and `net` every 1 s, `volumes` 5 s, `soc` 2 s, `raid` 15 s,
`drives` 60 s. `drives` shells out to `sudo -n /opt/homebrew/bin/smartctl -A /dev/diskX`
serially for the enumerated drive list; enumerate drives once at start from
`diskutil list -plist` (internal `disk0` + external physical disks) and refresh the list every 60 s.
See the shell discipline rules below: no probe may block for longer than its deadline.
Never call a probe on the main actor; never block the UI.

## Data sources

- CPU: `host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO)` tick deltas (works on Apple Silicon).
- Memory: `host_statistics64(HOST_VM_INFO64)` page counts + `hw.memsize`, plus `vm.swapusage` sysctl.
- Volumes: `FileManager` `volumeAvailableCapacityForImportantUsageKey` / `volumeTotalCapacityKey`.
- Network counters: `sysctl([CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0])` → `if_msghdr2` → 64-bit
  `ifi_ibytes`/`ifi_obytes` for `en7`; rate = delta / elapsed.
- Link status/speed: `ioctl(SIOCGIFMEDIA)` on `en7`, or if that proves fiddly, parse
  `ifconfig en7` at the 15 s cadence. Must show `10 GbE` when active and react when it drops.
- SoC temps: IOHID C shim (see `/tmp/hid.c`). Start it with
  `IOHIDEventSystemClientCreateWithType(NULL, 1, NULL)` (3 args), read
  `IOHIDServiceClientCopyEvent(svc, 15, 0, 0)` and `IOHIDEventGetFloatValue(ev, 15 << 16)`.
  Keep the service list cached and only re-read values each tick; filter services whose `Product`
  property starts with `PMU tdie` for dies, plus `NAND CH0 temp` and `gas gauge battery`.
- NVMe temps: smartctl output parsing, `Temperature:` for composite and `Temperature Sensor N:`
  for the extra sensors (`disk0` has composite only).
- RAID: parse `diskutil appleRAID list`.

## Shell discipline (hard rules, learned the hard way on this host)

- **`diskutil info` is fine now.** It blocked earlier only because macOS was waiting on a consent
  prompt for removable-volume access, since granted; it now returns in 0.13 s for `disk4`. Keep
  `diskutil list -plist` for enumeration anyway, since it gives the whole device tree in one call,
  and keep the per-command deadlines below so a future consent prompt cannot freeze the widget.
- `screencapture` works now (same consent, granted). Use it for criterion 3 and keep `--render` as
  the second, run-loop-free way to get pixels.
- Every external command runs through one helper that enforces a deadline (10 s for `smartctl` per
  drive, 5 s for `diskutil`). On deadline: `terminate()`, wait 1 s, `SIGKILL`. A probe that times
  out records itself in `probeErrors` and leaves the previous value in place. The app must never
  hang because a child process hung.
- No interactive and no login-shell commands; `sudo -n` only, never plain `sudo`.

## Privileges, as measured

A launchd-started copy of the app reads all six external NVMe drives with no TCC grant and no Full
Disk Access: `sudo -n smartctl` runs as root through the existing `(ALL) NOPASSWD: ALL` rule, and raw
device reads are not TCC-gated. Verified from the installed `~/Applications/ServerHealth.app` under
launchd (`probeErrors: []`, live drive temperatures on the card).

So the only privilege is the passwordless sudo rule, and it already exists here. The app must still
say so when it is missing: a `drives` probe failure lands in `probeErrors`, and the footer shows it in
amber, naming the remedy (`/etc/sudoers.d/smartctl` line, as README documents). A denied probe retries
only on its normal 60 s cadence.

## Data sources

- CPU: `host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO)` tick deltas (works on Apple Silicon).
- Memory: `host_statistics64(HOST_VM_INFO64)` page counts + `hw.memsize`, plus `vm.swapusage` sysctl.
- Volumes: `FileManager` `volumeAvailableCapacityForImportantUsageKey` / `volumeTotalCapacityKey`.
- Network counters: `sysctl([CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0])` → `if_msghdr2` → 64-bit
  `ifi_ibytes`/`ifi_obytes` for `en7`; rate = delta / elapsed.
- Link status/speed: `ioctl(SIOCGIFMEDIA)` on `en7`, or if that proves fiddly, parse
  `ifconfig en7` at the 15 s cadence. Must show `10 GbE` when active and react when it drops.
- SoC temps: IOHID C shim (see `/tmp/hid.c`). Start it with
  `IOHIDEventSystemClientCreateWithType(NULL, 1, NULL)` (3 args), read
  `IOHIDServiceClientCopyEvent(svc, 15, 0, 0)` and `IOHIDEventGetFloatValue(ev, 15 << 16)`.
  Keep the service list cached and only re-read values each tick; filter services whose `Product`
  property starts with `PMU tdie` for dies, plus `NAND CH0 temp` and `gas gauge battery`.
- NVMe temps: smartctl output parsing, `Temperature:` for composite and `Temperature Sensor N:`
  for the extra sensors (`disk0` has composite only).
- RAID: parse `diskutil appleRAID list`.

## Shell discipline (hard rules, learned the hard way on this host)

- **`diskutil info` is fine now.** It blocked earlier only because macOS was waiting on a consent
  prompt for removable-volume access, since granted; it now returns in 0.13 s for `disk4`. Keep
  `diskutil list -plist` for enumeration anyway, since it gives the whole device tree in one call,
  and keep the per-command deadlines below so a future consent prompt cannot freeze the widget.
- `screencapture` works now (same consent, granted). Use it for criterion 3 and keep `--render` as
  the second, run-loop-free way to get pixels.
- Every external command runs through one helper that enforces a deadline (10 s for `smartctl` per
  drive, 5 s for `diskutil`). On deadline: `terminate()`, wait 1 s, `SIGKILL`. A probe that times
  out records itself in `probeErrors` and leaves the previous value in place. The app must never
  hang because a child process hung.
- No interactive and no login-shell commands; `sudo -n` only, never plain `sudo`.

## Permissions the app itself needs (TCC)

Granting the terminal access to removable volumes does **not** transfer to a separately launched
`.app` bundle. On first run macOS asks the app for removable-volume access when `smartctl` opens
`/dev/disk4`-`/dev/disk9`; if that is denied, or the prompt cannot appear because launchd started
the app, `smartctl` fails.

- Every probe puts its failure text into `probeErrors` and the footer shows it in amber. When the
  `drives` probe fails on a permission error, that text must name the remedy: "NVMe temps need Full
  Disk Access for ServerHealth.app".
- A denied probe retries only on its normal cadence, never in a tight loop.
- `README.md` carries the one-time grant: System Settings > Privacy & Security > Full Disk Access,
  add `~/Applications/ServerHealth.app`, then relaunch; mention that macOS asks the app on its own
  first launch and that the terminal's grants do not cover it.

## UI

- Borderless `.titled`-less `NSWindow`, transparent, `LSUIElement` app (no Dock icon),
  window level = `CGWindowLevelForKey(.desktopIconWindow) + 1`, because Finder's full-screen desktop
  picture window occupies exactly `desktopIconWindow` (-2147483603) on this macOS build and covers
  anything ordered at that level; one notch above is -2147483602, still below every ordinary window. So it sits on the desktop behind
  normal windows, `collectionBehavior` = canJoinAllSpaces + stationary + fullScreenAuxiliary.
- Size 380 wide, height driven by content, anchored bottom-right of `NSScreen.main` with a
  24 pt margin on first launch; the user can drag it, position persisted in `UserDefaults`.
- SwiftUI card: dark translucent rounded rect, 12 pt radius, white text, SF Mono style numerals.
  Sections in this order, each a compact row:
  1. Header: `wskn-macserver` hostname + `up 11h 38m`.
  2. CPU: percentage, a 60 s sparkline, load 1/5/15.
  3. Memory: used/total GB bar + swap.
  4. Storage: one bar per volume (`Internal 1.8 TB free`, `Data 12 TB free`).
  5. RAID: one line per set with a green/red dot and `M1 Mirror Online 2/2`.
  6. Temps: SoC max die + NAND + battery chips; drives as `disk4 47°C 54° 62°` rows
     (composite bold, per-sensor small).
  7. Net: `en7 10 GbE 10.100.5.10` plus live ↓/↑ MB/s.
  8. Footer: `updated 2s ago`, and probe errors in amber when any exist.
- Green ≤70 °C, amber 70-80, red >80 for temps. Bars amber >85 % used, red >95 %.
- Redraw 2 s timer on the main actor reading the latest snapshot. No animations.
- `NSStatusItem` with a small glyph and menu items: `Restart collectors`, `Quit`.
  It exists so the user can stop the app; do not add other menu items.

## CLI surface (required, used for verification)

`ServerHealth --dump` runs all probes once (drives probe allowed up to 20 s), prints one JSON
snapshot to stdout, exits 0. `--dump` must not open a window.

## Build / install

- `build.sh`: `swiftc -O` compiling `Sources/*.swift` + `Sources/hid.c` with
  `-import-objc-header Sources/hid.h` into `dist/ServerHealth.app/Contents/MacOS/ServerHealth`,
  writes `Contents/Info.plist` (`CFBundleIdentifier com.winson.serverhealth`, `LSUIElement true`,
  `LSMinimumSystemVersion`, high DPI), `codesign --force --sign -` the bundle.
  Fails loudly on any compiler warning.
- `install.sh`: build, copy to `~/Applications/ServerHealth.app`, write
  `~/Library/LaunchAgents/com.winson.serverhealth.plist` (`RunAtLoad`, `KeepAlive`,
  `StandardOutPath`/`StandardErrorPath` under `~/Library/Logs/ServerHealth.log`),
  `launchctl bootout` then `bootstrap gui/$UID`, print how to uninstall.
  Do not run `install.sh` in the agent's own verification unless the lead asked; a plain
  `open dist/ServerHealth.app` is enough for the agent's checks.

## Success criteria (agent must show evidence for each)

1. `./build.sh` succeeds with zero warnings; `dist/ServerHealth.app` exists and is signed ad hoc.
2. `dist/ServerHealth.app/Contents/MacOS/ServerHealth --dump` prints JSON whose values match
   ground truth: `top -l 2 -n 0` CPU/mem, `df -k /` and `df -k /Volumes/Data`, `diskutil appleRAID list`,
   `smartctl -A /dev/disk4` composite temp, `ifconfig en7` media line.
3. `open dist/ServerHealth.app` and prove pixels and placement:
   a. `screencapture -x /tmp/shw-desktop.png`, downscale with
      `sips -Z 1400 /tmp/shw-desktop.png --out /tmp/shw-small.png`, read that image, and confirm the
      card sits on the desktop (visible with no app windows in front), every section shows live
      numbers, nothing is clipped, no row is blank.
   b. `ServerHealth --render <path>.png` must also produce the same card through `ImageRenderer`
      (works from a plain `swiftc` binary only with `@main` + `@MainActor static func main()` and
      `-parse-as-library`), for a pixel check that needs no screen.
   c. Print the card's window metadata from `CGWindowListCopyWindowInfo` (`[.optionAll]`): one window
      owned by the app, layer `-2147483602` (`desktopIconWindow + 1`), bounds inside the visible frame.
4. Kill -TERM the app and confirm it exits (no zombie, no crash log in
   `~/Library/Logs/DiagnosticReports`).
5. `README.md` documents install, uninstall, how to move the widget, and the one privilege the app
   needs (`sudo -n smartctl` for the NVMe temperature probe).
