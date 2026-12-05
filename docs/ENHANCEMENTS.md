# GNirl hardening — batch log

Date: 2026-12-05
Baseline: `main` @ `7dd80ba` (2 commits, README-only docs)
Target device: Meta Quest 3S (`340YC10GBS01FM`, Android 14 / SDK 34, `ro.build.fingerprint …/panther:14/…`), macOS on Apple Silicon.

This file records what changed in the supervisor, why, and the evidence used.
Historical entries are append-only.

---

## Batch 1 — Build & packaging

| Change | Reason |
| --- | --- |
| `.gitignore` for `.build/`, `*.dSYM`, `dist/`, `*.log`; untracked committed `.build/` | The repo shipped the original author's SwiftPM module cache. `swift build` failed on any other machine: `error: PCH was compiled with module cache path '/Users/lg/Desktop/Tethered/.build/…'`, `error: missing required module 'SwiftShims'`. |
| `build.sh` builds universal (`--arch arm64 --arch x86_64`), prints `lipo -archs`, ad-hoc signs | Shipping an arm64-only binary silently breaks Intel Macs. |
| `scripts/install.sh`, `scripts/make-dmg.sh` | Replaces the manual `cp -r` + Gatekeeper dance with one reproducible command, and adds a distributable DMG. |
| Removed stale `GNirl.app/Contents/MacOS/Tethered` | Leftover binary from the app's previous name; it was inside the bundle but unused. |

## Batch 2 — Correctness (crashes and stale processes)

Four defects were found by running the app, not by reading it:

1. **`terminationStatus` aborts the process.**
   `healthTick()` read `process.terminationStatus` while the task was alive. `-[NSConcreteTask terminationStatus]` raises `NSInvalidArgumentException` ("task still running"), which terminates the process with `SIGABRT`.
   Crash report: `~/Library/Logs/DiagnosticReports/GNirl-…-100258.ips` → `objc_exception_throw → -[NSConcreteTask terminationStatus] → GnirehtetService.healthTick()`.
   **Symptom in the field:** the app died ~5 s after every connect, leaving an orphaned `gnirehtet` and a tunnel nobody supervised.
   **Fix:** never read the status while running; the termination handler owns that transition.

2. **Orphaned relay blocks the next launch.**
   A crashed instance leaves `gnirehtet run` bound to TCP 31416, so the next launch exits with `ERROR Main: Execution error: IO error: Address already in use (os error 48)`.
   **Fix:** `clearStaleRelay()` kills only a listener on 31416 whose command is `gnirehtet` (verified via `lsof -nP -iTCP:31416 -sTCP:LISTEN -t` + `ps`).

3. **Two supervisors from one app.**
   `App.init` started timers and wired callbacks; SwiftUI constructs the `App` struct more than once, so the side effects ran twice and two supervisors fought over the relay port.
   **Fix:** `AppModel.shared` singleton owns the objects; `App.init` is now inert.

4. **A superseded process tore down the live supervisor.**
   The losing `gnirehtet`'s `terminationHandler` called `stopAllTimers()`, silencing health checks for the process that was actually running.
   **Fix:** the termination handler ignores any process that is not the currently owned one (`gnirehtetProcess === finished`).

Supporting fix: `Shell.run` used `readDataToEndOfFile()`, which never returns when a daemonized child inherits the pipe's write end — `adb` starting its server does exactly that. Every call is now timeout-bounded (10 s default, 180 s for `gnirehtet install`) and kills the child on expiry.

## Batch 3 — Real tunnel verification

Previously "connected" meant "the host process is alive and the serial is listed". A dead or blackholed device-side VPN looked healthy.

Verified facts on the Quest 3S (shell uid, no root):

- `ip addr show tun0` → up: `<POINTOPOINT,UP,LOWER_UP> … inet 10.0.0.2/32`; absent when the VPN is down.
- `/proc/net/dev` line `tun0:` → field 1 = RX bytes, field 9 = TX bytes. Works; `/sys/class/net/tun0/statistics/*` is SELinux-denied.
- `dumpsys activity services com.genymobile.gnirehtet` → `ServiceRecord{…}` + `startRequested=true` + `isForeground=true` when live, `(nothing)` when stopped. Grepping for `"0 ServiceRecord"` is not a valid negative test (that string never appears).
- `dumpsys connectivity` exposes `VpnTransportInfo{… sessionId=Gnirehtet …}` — the strongest single proof, used only in the self-test path.

The health check every 5 s now requires the interface **and** the started `VpnService`; two consecutive failures trigger `restartTunnel()` which tears down both sides (`SIGINT` + `am force-stop com.genymobile.gnirehtet`) and reconnects.

Throughput is computed from the counter deltas (counter resets after a reconnect are detected and do not produce spikes).

## Batch 4 — Quest-specific power handling

`svc power stayon usb` is a trap on this headset: `dumpsys battery` reports `AC powered: true, USB powered: false` and `dumpsys power` shows `mPlugType=1` (AC), so the USB bit alone leaves the display timeout armed. GNirl uses `svc power stayon true` (all plug bits), records the previous `settings get global stay_on_while_plugged_in`, and restores it on disconnect and on app termination.

Battery parse: `level:` plus charging from `AC powered: true` or `status: 2|5` — `USB powered` is false even while charging.

## Batch 5 — UX

- Device name parsing fixed: `adb devices -l` puts `product:… model:Quest_3S device:… transport_id:…` on one line; splitting with `maxSplits: 3` merged those tokens so the menu showed a bare serial. Now the menu shows **Quest 3S**.
- Menu bar shows the live combined rate next to the icon.
- Menu shows uptime, RX/TX, battery, and **Tunnel verified / unverified**.
- New toggles (persisted): auto-connect on plug-in, auto-reconnect, keep headset awake, notify on drop, launch at login (`LaunchAgent`, since `SMAppService` needs a signed bundle).
- **Test Connection** self-test: DNS resolution through the tunnel plus a byte-counter delta (`dns=ok iface=up traffic=flowing`).
- **Port Forwards** window: `adb reverse` rules with persistence and automatic re-application after reconnect. Rules are read from `adb reverse --list` filtered to `tcp:→tcp:` pairs, and `tcp:31416` (gnirehtet's own relay) is never listed or removed — `adb reverse --remove-all` would have deleted it and broken the tunnel.
- **Notifications** on drop/reconnect/self-test, via `UNUserNotificationCenter` with an `osascript` fallback (ad-hoc signed apps are often denied authorization).
- **Persistent log** at `~/Library/Logs/GNirl/gnirl.log`, 2 MB rotation, rate-limited health summary every 30 s.
- Tool paths resolve across `/opt/homebrew`, `/usr/local`, MacPorts and the Android SDK, falling back to `command -v` via a login shell — no hardcoded `/opt/homebrew/bin`.
- Supervisor timers moved from `Timer` to GCD dispatch sources so they are not tied to run-loop modes.

## Verification performed

- Clean `swift build -c release --arch arm64 --arch x86_64` → `Architectures: x86_64 arm64`.
- Auto-connect with no user interaction: `Auto-connect: 340YC10GBS01FM appeared` → `gnirehtet running` → `tun0` up.
- Health loop: `Health: iface=up vpn=up ↓2.9 KB/s ↑2.2 KB/s`.
- Self-test from the menu: `Self-test: dns=ok iface=up traffic=flowing`.
- Port forward manager (isolated harness): add/remove/reapply/removeAll, `adb reverse --list` clean afterwards.
- Clean teardown: `Disconnect` → `gnirehtet` gone, `tun0` gone, `stay_on_while_plugged_in` back to `0`.
- No crash reports after the `terminationStatus` fix.
