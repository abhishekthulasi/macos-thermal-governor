# macOS Thermal Governor

A small background daemon for fanless Apple Silicon MacBooks. When your Mac gets warm under sustained load, it turns on Low Power Mode for you, then turns it back off once the machine cools down.

It's built for people whose work comes in short bursts rather than long heavy renders, and who don't mind trading a bit of sustained speed to keep the laptop cooler and go easier on the battery over time.

## How it works

The daemon doesn't poll. It stays asleep until macOS fires a thermal or power-state notification, then reacts based on how warm the machine is and what you already have set:

* **Short bursts stay at full speed.** When macOS reports a `Fair` thermal state, the daemon waits 45 seconds before doing anything. If the burst finishes and the Mac cools back to `Nominal`, nothing changes.
* **Sustained or heavy heat flips Low Power Mode on.** If `Fair` holds past 45 seconds, or if the state jumps straight to `Serious` or `Critical`, the daemon enables Low Power Mode.
* **Your own settings stay intact.** Before changing anything, it reads both Battery and AC profiles and only turns on Low Power Mode where the profile is currently set to normal (`0`). If you already turned on Low Power Mode (`1`) or High Power Mode (`2`) on a profile, it leaves that profile alone.
* **Manual overrides win right away.** If you turn off Low Power Mode yourself while the daemon is throttling, it drops ownership instead of fighting you.
* **Cooldown keeps counting across sleep.** Once thermal state returns to `Nominal`, it waits 120 seconds before turning off the profiles it enabled. Closing the lid doesn't pause that timer.
* **Clean recovery on exit or crash.** It writes which profiles it owns to disk before touching `pmset`. On `SIGTERM` or `SIGINT`, it restores only those profiles before exiting. If it crashes and restarts during the same boot, it picks up ownership and cleans up once the Mac cools down.

<details>
<summary>Under the hood</summary>

* **Language and dependencies:** Written in Swift 6 using SwiftPM with zero external packages.
* **Observation:** Listens to `ProcessInfo.thermalStateDidChangeNotification` and `.NSProcessInfoPowerStateDidChange` on the main run loop.
* **Timers:** Uses Swift's monotonic `ContinuousClock` so debounce, cooldown, and snooze timers keep advancing during sleep without breaking on NTP clock jumps.
* **Crash-safe state:** Writes daemon-owned profiles to `/var/run/macos-thermal-governor/state` using `O_NOFOLLOW`, `fsync`, and atomic `rename` before running `pmset`. macOS clears `/var/run` on reboot, and the state codec also checks `ProcessInfo.systemUptime` for custom `--state-file` paths.
* **Strict parsing:** `PmsetParser` supports both `lowpowermode` and `powermode` keys, isolates `Battery Power:` and `AC Power:` sections, and fails closed on empty, unexpected, or conflicting output.
* **Local IPC:** Serves single-line commands over a bounded `AF_UNIX` `SOCK_STREAM` socket at `/var/run/macos-thermal-governor/control.sock` (`0750` directory, `0660` socket, `root:admin`).
* **Signals:** Catches `SIGTERM` and `SIGINT` through `DispatchSource` and drains the serial `GovernorRuntime` actor before restoring `pmset` and exiting.

</details>

## Limits and tradeoffs

* **Root access and `pmset`:** Apple doesn't expose a public API (root or non-root) to toggle Low Power Mode on macOS. Every observation, timer, signal, and socket primitive here uses documented macOS APIs, and all power changes sit behind one isolated adapter (`PmsetAdapter`) that calls `/usr/bin/pmset` as root from a `LaunchDaemon`. While `pmset` and its `-g`, `-b`, and `-c` flags are documented in `pmset(1)`, the `lowpowermode` and `powermode` keys themselves aren't in the man page. If Apple changes those keys or the output format, the parser rejects the output and skips the write rather than guessing.
* **Inactive power-profile edits:** macOS only fires `.NSProcessInfoPowerStateDidChange` when Low Power Mode changes on the active power source. Changing your Battery setting while plugged into AC won't notify the daemon until the next thermal event or power switch.
* **Not notarized:** Releases aren't notarized through Apple's paid Developer Program, so Gatekeeper blocks a normal double-click on the `.pkg` until you clear the quarantine flag or open it with Control-click.

## Thermal and performance impact

Measured on an M4 MacBook Air under a sustained 10-thread full CPU load comparing normal mode against Low Power Mode:

| Metric | Nominal (Full Performance) | Low Power Mode | Difference |
| :--- | :--- | :--- | :--- |
| **Peak core temp** | 78°C | 50°C | -28°C |
| **Average core temp** | ~67°C to 74°C | ~45°C to 49°C | ~-22°C to -25°C |
| **Compute throughput** | 1,024 H/s (60 FPS) | 432 H/s (28 FPS) | Power capped |

#### Nominal under sustained load
![Full Performance Under Load](assets/benchmark-nominal.png)

#### Low Power Mode under sustained load
![Low Power Mode Under Load](assets/benchmark-lowpower.png)

## Requirements

* Apple Silicon Mac (M1 or later)
* macOS 14 Sonoma or later
* Admin access to install the `LaunchDaemon`
* Swift 6 toolchain (Xcode or Xcode Command Line Tools) if building from source

## Install

### Installer package

1. Download `macos-thermal-governor-0.3.0.pkg` from [Releases](../../releases/latest).
2. Clear the Gatekeeper quarantine flag (or Control-click the `.pkg` and choose **Open**):
   ```bash
   xattr -d com.apple.quarantine ~/Downloads/macos-thermal-governor-0.3.0.pkg
   ```
3. Run the installer. It installs the binary and registers the `LaunchDaemon` to start at boot.

### Build from source

1. Clone the repo:
   ```bash
   git clone [https://github.com/abhishekthulasi/macos-thermal-governor.git](https://github.com/abhishekthulasi/macos-thermal-governor.git)
   cd macos-thermal-governor
   ```
2. Run the test suite and build a `.pkg` directly:
   ```bash
   ./packaging/build-pkg.sh
   ```
   Or build and install the release binary by hand:
   ```bash
   swift test
   swift build -c release
   BIN_DIR="$(swift build -c release --show-bin-path)"

   sudo cp "${BIN_DIR}/macos-thermal-governor" /usr/local/bin/
   sudo chmod 755 /usr/local/bin/macos-thermal-governor
   sudo cp com.local.macos-thermal-governor.plist /Library/LaunchDaemons/
   sudo chown root:wheel /Library/LaunchDaemons/com.local.macos-thermal-governor.plist
   sudo chmod 644 /Library/LaunchDaemons/com.local.macos-thermal-governor.plist
   sudo launchctl bootstrap system /Library/LaunchDaemons/com.local.macos-thermal-governor.plist
   ```

## CLI control and logs

Local admin accounts can talk to the running daemon without `sudo`:

```bash
macos-thermal-governor status
# phase=idle thermal=0(Nominal) owned=none snooze_remaining_sec=0 dry_run=false

macos-thermal-governor snooze        # defaults to 3600s (clamped to 60..86400)
macos-thermal-governor snooze 1800   # pause thermal control for 30 minutes
macos-thermal-governor resume        # resume right away and re-check thermal state
```

To watch how it behaves without root or `pmset` writes, run it in `--dry-run` mode:

```bash
macos-thermal-governor --dry-run

# In another terminal:
macos-thermal-governor status --socket "/tmp/macos-thermal-governor-dryrun-$(id -u)/control.sock"
```

Available daemon flags: `--debounce-sec N`, `--cooldown-sec N`, `--socket PATH`, `--state-file PATH`, `--dry-run`.

Watch the daemon log:

```bash
tail -f /var/log/macos-thermal-governor.log
```

Sample startup line:

```text
[2026-12-20T13:39:55Z] Started (dry_run=false, debounce=45s, cooldown=120s, socket=/var/run/macos-thermal-governor/control.sock, state=/var/run/macos-thermal-governor/state, initial_thermal=[0] Nominal)
```

## Uninstall

If you used the `.pkg`:

```bash
sudo macos-thermal-governor-uninstall
```

If you installed by hand:

```bash
sudo launchctl bootout system/com.local.macos-thermal-governor 2>/dev/null || true
sudo rm -f /Library/LaunchDaemons/com.local.macos-thermal-governor.plist
sudo rm -f /usr/local/bin/macos-thermal-governor
sudo rm -f /var/log/macos-thermal-governor.log*
sudo rm -rf /var/run/macos-thermal-governor
```

If Low Power Mode is still on afterward and you want it off, run `sudo /usr/bin/pmset -a lowpowermode 0` or switch it in System Settings.

## License

[MIT](LICENSE)