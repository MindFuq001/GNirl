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

## Batch 6 — Latency, sparkline, optional radio control

| Change | Evidence / reason |
| --- | --- |
| Tunnel RTT every 30s | `nc -q 0 -w 2 <host> 443` on the device, timed with `date +%s%N`. Without `-q 0`, nc waits for the server to close and reports up to the `-w` timeout — measured 1,394 ms vs 15–22 ms with `-q 0`. ICMP is not tunnelled by gnirehtet, so `ping` is useless for this. |
| Rolling sparkline in the menu | 60 samples of combined bytes/s from the health loop (~5 min). SwiftUI `Path`/`Canvas` is **not drawn inside AppKit menu items**, so it is rendered from block glyphs (`▁▂▃▄▅▆▇█`) in a monospaced `Text`. |
| Menu colours | SwiftUI renders non-interactive `Text` in a menu as a *disabled* menu item, which AppKit dims to gray — that was the washed-out stats block. Explicit adaptive colours fix it: ink (near-black/near-white), navy, slate, green/orange/red for state, each with light and dark variants. |
| Optional "Disable device Wi-Fi while tethered" | `svc wifi disable`. Symmetric by construction: ownership of the change is recorded *before* the radio is touched, and the restore is verified by reading `settings get global wifi_on` back. An earlier version read the state first, hit a restore still in flight, and left the radio off with no flag to turn it back on. Restored on disconnect, on quit and on the next launch after a crash. |
| Radio-change caveat | Disabling Wi-Fi makes Android tear the VpnService down and back up; the supervisor saw `Client #0 disconnected`, logged two bad samples and restarted the tunnel within ~15s. Documented rather than hidden. |

## Batch 7 — Signing and notarization pipeline

- `GNirl.entitlements`: unsandboxed (must exec `adb`/`gnirehtet`), hardened runtime enabled at signing.
- `scripts/sign.sh`: prefers **Developer ID Application**, falls back to **Apple Development**, then ad-hoc; Developer ID signatures are timestamped (notarization rejects untimestamped ones).
- `scripts/notarize.sh`: `notarytool submit --wait` → `stapler staple` (DMG **and** app) → `spctl` assessment.
- `scripts/release.sh`: fails fast with setup instructions when no Developer ID certificate exists, instead of producing a DMG that Gatekeeper blocks.
- `scripts/preflight-signing.sh`: identities, notary profile, toolchain, entitlements.
- `build.sh` no longer signs: signing is a separate step so a Developer ID signature is never overwritten by an ad-hoc one.

Verified on this machine: signed with `Apple Development: … (QS48GFDT4C)`, hardened runtime on, entitlements applied, app launches and auto-connects.

**Why notarization is needed for more than Gatekeeper:** `UNUserNotificationCenter` answered *"Notifications are not allowed for this application"* even after the app was signed with an Apple Development certificate, so the notification path stays on the AppleScript fallback until a Developer ID + notarized build exists. That reason is now logged at startup.

## Verification performed

- Clean `swift build -c release --arch arm64 --arch x86_64` → `Architectures: x86_64 arm64`.
- Auto-connect with no user interaction: `Auto-connect: 340YC10GBS01FM appeared` → `gnirehtet running` → `tun0` up.
- Health loop: `Health: iface=up vpn=up ↓2.9 KB/s ↑2.2 KB/s`.
- Self-test from the menu: `Self-test: dns=ok iface=up traffic=flowing`.
- Port forward manager (isolated harness): add/remove/reapply/removeAll, `adb reverse --list` clean afterwards.
- Clean teardown: `Disconnect` → `gnirehtet` gone, `tun0` gone, `stay_on_while_plugged_in` back to `0`.
- No crash reports after the `terminationStatus` fix.
- Wi-Fi toggle: ON → `wifi_on=0` with the tunnel still carrying traffic; OFF → `wifi_on=1`; crash (SIGKILL) while disabled → next launch restored the radio.
- Forced drop (SIGTERM to gnirehtet) → `exited (code 0)` → retry → reconnected with traffic in ~12s.
- Signature: `Authority=Apple Development`, `TeamIdentifier=QS48GFDT4C`, hardened runtime, `spctl` rejected (expected without notarization).
