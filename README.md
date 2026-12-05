# GNirl

**GNirl** is a native macOS menu bar app that provides reliable Android reverse tethering over USB. It wraps [gnirehtet](https://github.com/Genymobile/gnirehtet) with automatic reconnection, real tunnel verification, health monitoring, and ADB keepalive — solving the stability issues that make raw gnirehtet unusable for long sessions.

Verified end-to-end against a **Meta Quest 3S** (Android 14 / SDK 34) as well as phones.

## The Problem

gnirehtet works great for a few seconds, then silently dies. ADB connections go stale, the tunnel drops on idle, macOS power management kills the USB link, and the Java/Rust client crashes with no recovery. You're left restarting the process every 10 seconds.

Worse, the failure is invisible: the host process can be perfectly healthy while the *device-side* VPN is dead or blackholed, so "connected" tells you nothing.

GNirl fixes all of that.

## Features

- **Menu bar app** — lives in your status bar, zero windows needed
- **Live throughput** — RX/TX rate next to the icon plus a rolling sparkline, read from the device's `tun0` counters
- **Tunnel RTT** — device-side TCP handshake timing over the tunnel, refreshed every 30s
- **Real tunnel verification** — checks that the device VPN interface exists, that the gnirehtet `VpnService` is actually started, and that bytes are moving; a blackholed tunnel triggers an automatic restart
- **Automatic reconnection** — detects device disconnects, gnirehtet crashes, and ADB staleness within 5 seconds and reconnects with exponential backoff (2s → 30s)
- **Auto-connect on plug-in** — reconnects to the last device (or the only attached one) with no clicks
- **Headset stay-awake** — keeps the device from dozing while tethered, which is what kills the VpnService on standalone VR; restores your original setting on disconnect
- **Optional Wi-Fi off while tethered** — forces all traffic through the Mac; restores the radio on disconnect, on quit, and after a crash
- **ADB keepalive** — periodic device pings to prevent USB idle sleep
- **Sleep management on the Mac** — prevents macOS from sleeping while connected, reconnects on wake
- **Port forwards** — `adb reverse` manager so the headset can reach your Mac's `localhost` dev servers (rules are re-applied automatically after every replug)
- **Self-test** — one click that proves DNS resolution through the tunnel plus real byte movement
- **Notifications** — told about drops and recoveries while you're wearing the headset
- **Persistent logs** — `~/Library/Logs/GNirl/gnirl.log` with rotation, so post-mortem debugging is possible
- **Launch at login** — via a `LaunchAgent`
- **Colored status icons** and **custom icon support**

## Requirements

- macOS 14+ (Sonoma or later)
- [ADB](https://developer.android.com/studio/releases/platform-tools) — `brew install --cask android-platform-tools`
- [gnirehtet](https://github.com/Genymobile/gnirehtet) — `brew install gnirehtet`
- Android device with **USB debugging** enabled (Quest: enable **Developer Mode** in the Meta Horizon app, then accept the "Allow USB debugging" prompt in the headset)

## Installation

```
# Install dependencies
brew install --cask android-platform-tools
brew install gnirehtet

# Clone, build (universal arm64 + x86_64), and install to /Applications
git clone https://github.com/MindFuq001/GNirl.git
cd GNirl
./scripts/install.sh
```

Build only, without installing:

```
./build.sh          # -> ./GNirl.app
open GNirl.app
```

Build a distributable DMG:

```
./scripts/make-dmg.sh   # -> ./dist/GNirl-<version>.dmg
```

### From Source (manual)

```
swift build -c release --arch arm64 --arch x86_64
cp "$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/GNirl" GNirl.app/Contents/MacOS/GNirl
codesign --force --deep --sign - GNirl.app
open GNirl.app
```

> The repo used to commit `.build/` with the original author's module cache, which made `swift build` fail on every other machine ("PCH was compiled with module cache path ... Desktop/Tethered"). That directory is now gitignored; a stale local copy is safe to delete.

## Usage

1. **Plug in your Android device / headset** via USB (USB debugging must be enabled and authorized)
2. **Open GNirl** — it appears in the menu bar
3. Click your device (or let auto-connect do it)
4. Done — the icon turns green and the device has internet through your Mac

The first time you connect, GNirl automatically installs the gnirehtet APK on the device.

### Menu Bar

| Icon | Meaning |
| --- | --- |
| Green icon | Connected and verified |
| Red icon | Dropped/error — will auto-reconnect |
| Orange icon | Connecting |
| Gray icon | Idle, waiting for device |

The menu shows the device model, uptime, live rates, battery level, and whether the tunnel is **verified** or still **unverified** (connect established, traffic not yet confirmed).

### Important: Stop / uninstall the VPN when you're done

gnirehtet sets up a VPN/tunnel on the device. If you unplug without stopping it, the device can be left with the VPN active and lose Wi-Fi/mobile data.

When you're finished:

1. Choose **Disconnect** in GNirl so the tunnel is torn down on the device (and the stay-awake setting is restored)
2. Only then unplug the USB cable

If the device gets stuck:

- Reconnect it to USB and use GNirl to stop the tunnel, **or** toggle airplane mode / reboot to clear the stale VPN state.

GNirl also kills a leftover `gnirehtet` that still holds the relay port from a previous crash, which is the usual cause of "Address already in use (os error 48)".

## Port Forwards

**Port Forwards…** in the menu exposes macOS ports to the device over USB (`adb reverse tcp:PORT tcp:PORT`). Inside the headset, `127.0.0.1:PORT` then reaches your Mac's `localhost:PORT` — useful for hitting a local dev server without exposing it to the network.

- Rules are saved and re-applied after every reconnect (adb drops them on replug)
- GNirl never removes gnirehtet's own relay rule (`tcp:31416`); "Remove All" only removes your forwards

## Signing, notarization and distribution

Ad-hoc signing is fine locally, and `./scripts/install.sh` keeps working with no
Apple account. Distributing a build that passes Gatekeeper on someone else's Mac
needs a **Developer ID Application** certificate, which requires a paid Apple
Developer Program membership.

```
./scripts/preflight-signing.sh   # what this machine can and cannot do
./scripts/sign.sh                # best identity available (Developer ID > Apple Development > ad-hoc)
./scripts/notarize.sh            # submit the DMG, staple, verify with spctl
./scripts/release.sh             # build -> sign -> dmg -> notarize -> staple
```

One-time setup for release:

1. Enroll in the Apple Developer Program ($99/yr)
2. Certificates → **+** → *Developer ID Application* → download and install
3. Store notary credentials (app-specific password from appleid.apple.com):

```
xcrun notarytool store-credentials "gnirl" \
  --apple-id "you@example.com" --team-id "TEAMID" --password "app-specific-password"
```

`release.sh` refuses to run without the certificate rather than silently
shipping something Gatekeeper will block. `GNirl.entitlements` keeps the app
unsandboxed (it must exec `adb`/`gnirehtet`) and enables the hardened runtime
for notarization.

## Logs

- In-app: **Open Log Window** (copy/clear)
- On disk: `~/Library/Logs/GNirl/gnirl.log` (rotates at 2 MB to `gnirl.1.log`) — **Reveal Log File** in the menu

A healthy connection logs a line every 30 seconds:

```
Health: iface=up vpn=up ↓12.4 KB/s ↑3.1 KB/s
```

If you see `Device VPN not up (sample 1/2)`, GNirl will restart the tunnel automatically.

## How It Works

GNirl is a thin Swift supervisor around gnirehtet:

1. **ADBWatcher** polls `adb devices -l` every 3 seconds, resolving real device names (`model:` field) and driving auto-connect
2. **GnirehtetService** launches `gnirehtet run <serial>` as a child process and supervises it with GCD dispatch sources:
   - **Health check every 5s**: host process alive → device still in `adb devices` → `tun0` present → `GnirehtetService` `startRequested=true` → counters advancing
   - **Keepalive every 10s**: `adb shell echo ping`
   - **Power probe every 30s**: battery level, wakefulness, re-assert stay-awake if the device dozed
   - **Exponential backoff reconnect**: 2s → 4s → 8s → 30s max
   - **IOPMAssertion** to prevent Mac sleep while connected
   - **Graceful SIGINT shutdown** on disconnect (SIGKILL leaves a stale device VPN)
   - **Stale relay cleanup** before every launch (kills only a gnirehtet listener on port 31416)
   - **Process identity checks** so a superseded process exiting can't tear down the live supervisor

### Custom Status Icons

Drop PNG files into `GNirl.app/Contents/Resources/` with these names:

| File | Shown when |
| --- | --- |
| `status_connected.png` | Connected |
| `status_connecting.png` | Connecting |
| `status_error.png` | Dropped/error |
| `status_idle.png` | Idle/disconnected |

Icons are automatically scaled to 20pt for the menu bar. Any resolution works.

### Custom App Icon

Convert your PNG to `.icns` and place it at `GNirl.app/Contents/Resources/AppIcon.icns`.

## Troubleshooting

### Device not showing in the menu bar

- Make sure **USB debugging** is enabled and authorized; `adb devices` in Terminal should show `device`, not `unauthorized`
- Try a different USB cable (some are charge-only, no data)
- On a phone, set USB mode to **File Transfer** or **Charging** (not "USB tethering" — that's the opposite direction)

### Connected but the device still has no internet

Open the menu and check **Tunnel verified**. If it says unverified, run **Test Connection**. GNirl restarts a tunnel whose device-side VPN disappeared; the log names the cause.

On Quest, the headset suspends aggressively when idle and can kill the VpnService — keep **Keep headset awake** enabled while tethered.

### The tunnel drops right after I toggle device Wi-Fi

Android tears the VPN down and re-creates it when the radio changes. GNirl
detects the dead tunnel within ~10s and restarts it; expect one brief hiccup
when you flip that toggle. It is off by default because the tunnel already
carries all device traffic — use it when you specifically want the radio off.

### "Address already in use (os error 48)" in the log

A previous gnirehtet still owns port 31416. GNirl kills it automatically before launching; if you see it repeatedly, check for a second GNirl instance running from a different path.

### gnirehtet "Fail to deregister TCP stream" warnings

Harmless gnirehtet noise from its Rust TCP stack. Traffic flows normally.

### Notifications never appear

GNirl logs why on startup:

```
Notifications: system center authorized
Notifications: denied in System Settings — using AppleScript fallback
Notifications: system center unavailable (Notifications are not allowed for this application) — using AppleScript
```

macOS refuses `UNUserNotificationCenter` to apps that are only ad-hoc or
development signed, so the last message is expected until the app is signed with
a Developer ID certificate and notarized. The AppleScript fallback can itself be
suppressed by Focus/DND or by Script Editor's notification settings.

### App won't launch (unidentified developer)

Right-click `GNirl.app` → **Open** → **Open**. One-time Gatekeeper bypass for an ad-hoc signed app.

## Credits

- [gnirehtet](https://github.com/Genymobile/gnirehtet) by Genymobile — the reverse tethering engine
- Built with Swift and SwiftUI

## License

MIT
