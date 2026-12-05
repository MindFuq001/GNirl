import Foundation

/// Device-side inspection over adb.
///
/// The host process staying alive says nothing about whether the phone/headset
/// actually has a working tunnel: the VpnService on Android can be killed or
/// restart into a "connected but blackholed" state while `gnirehtet run` keeps
/// merrily running on the Mac. Everything here asks the device directly.
enum DeviceProbe {
    struct TunnelStats: Equatable {
        var interfaceUp: Bool = false
        var rxBytes: Int = 0
        var txBytes: Int = 0

        static let down = TunnelStats()
    }

    struct Battery: Equatable {
        var level: Int
        var charging: Bool
    }

    struct SelfTest {
        var dnsOK: Bool
        var interfaceUp: Bool
        var rxBytes: Int
        var txBytes: Int
    }

    // MARK: - Tunnel

    /// One adb round trip gives us both the interface state and the counters.
    static func tunnelStats(serial: String) -> TunnelStats {
        guard let adb = ToolPaths.adb else { return .down }
        let output = Shell.run(adb, [
            "-s", serial, "shell",
            "cat /proc/net/dev 2>/dev/null; echo '--IP--'; ip addr show tun0 2>/dev/null"
        ])

        var stats = TunnelStats()
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("tun0:"), trimmed.contains("--IP--") == false else { continue }
            let fields = trimmed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            // fields[0] == "tun0:", [1] == rx bytes, [9] == tx bytes
            if fields.count >= 10 {
                stats.rxBytes = Int(fields[1]) ?? 0
                stats.txBytes = Int(fields[9]) ?? 0
            }
        }

        if let ipSection = output.components(separatedBy: "--IP--").last {
            stats.interfaceUp = ipSection.contains("inet ") || ipSection.contains("state UP")
        }
        return stats
    }

    /// True when the gnirehtet VpnService exists and is actually started on the
    /// device. A leftover, stopped ServiceRecord still appears in dumpsys, so
    /// both the record and `startRequested=true` are required.
    static func vpnServiceRunning(serial: String) -> Bool {
        guard let adb = ToolPaths.adb else { return false }
        let output = Shell.run(adb, [
            "-s", serial, "shell",
            "dumpsys activity services com.genymobile.gnirehtet 2>/dev/null"
        ])
        return output.contains("ServiceRecord{")
            && output.contains("startRequested=true")
            && !output.contains("app=null")
    }

    // MARK: - Power / display

    /// `nil` when the device does not answer.
    static func isAwake(serial: String) -> Bool? {
        guard let adb = ToolPaths.adb else { return nil }
        let output = Shell.run(adb, [
            "-s", serial, "shell",
            "dumpsys power 2>/dev/null | grep -m1 mWakefulness="
        ])
        guard let value = output.components(separatedBy: "mWakefulness=").last?
            .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value.hasPrefix("Awake") || value.hasPrefix("Dreaming")
    }

    /// Keeps the headset from dozing while tethered. Android otherwise suspends
    /// aggressively and tears down the VpnService.
    ///
    /// `stayon usb` only sets the USB plug bit, but the Quest 3S reports its
    /// link as AC (`mPlugType=1`), so `usb` silently does nothing there.
    /// `true` sets all plug bits and also restores cleanly with `false`.
    static func setStayAwake(serial: String, enabled: Bool) {
        guard let adb = ToolPaths.adb else { return }
        Shell.run(adb, ["-s", serial, "shell", "svc power stayon \(enabled ? "true" : "false") 2>/dev/null"])
    }

    /// The persisted global setting GNirl overwrites, so it can be put back.
    static func stayOnWhilePluggedIn(serial: String) -> Int? {
        guard let adb = ToolPaths.adb else { return nil }
        let output = Shell.run(adb, ["-s", serial, "shell", "settings get global stay_on_while_plugged_in 2>/dev/null"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Int(output)
    }

    static func restoreStayOnWhilePluggedIn(serial: String, value: Int?) {
        guard let adb = ToolPaths.adb, let value else { return }
        Shell.run(adb, ["-s", serial, "shell", "settings put global stay_on_while_plugged_in \(value) 2>/dev/null"])
    }

    /// Round-trip latency to a public endpoint over the tunnel, measured on the
    /// device. `nc` opens a real TCP connection (DNS/ICMP don't reflect the
    /// tunnel usefully: gnirehtet does not carry ICMP). Returns milliseconds,
    /// or `nil` if the shell could not measure.
    static func tunnelLatency(serial: String, host: String = "1.1.1.1", port: Int = 443) -> Int? {
        guard let adb = ToolPaths.adb else { return nil }
        let output = Shell.run(adb, [
            "-s", serial, "shell",
            // `-q 0` quits as soon as stdin hits EOF, so the measurement is the
            // TCP handshake only — without it nc waits for the server to close
            // and inflates the number by up to the -w timeout (1.4s observed).
            "s=$(date +%s%N); nc -q 0 -w 2 \(host) \(port) </dev/null >/dev/null 2>&1; " +
            "e=$(date +%s%N); echo $(( (e-s)/1000000 ))"
        ], timeout: 12)
        guard let value = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        // Anything at the 2s timeout is "unreachable", not a real latency.
        return value >= 1800 ? nil : value
    }

    // MARK: - Wi-Fi

    static func wifiEnabled(serial: String) -> Bool? {
        guard let adb = ToolPaths.adb else { return nil }
        let output = Shell.run(adb, [
            "-s", serial, "shell", "settings get global wifi_on 2>/dev/null"
        ]).trimmingCharacters(in: .whitespacesAndNewlines)
        switch output {
        case "1": return true
        case "0": return false
        default: return nil
        }
    }

    /// Turns the device radio off while tethered. The tunnel rides the USB
    /// cable, so this does not interrupt connectivity — it stops the device
    /// from preferring Wi-Fi and leaking traffic around the tunnel.
    static func setWifi(serial: String, enabled: Bool) {
        guard let adb = ToolPaths.adb else { return }
        Shell.run(adb, ["-s", serial, "shell", "svc wifi \(enabled ? "enable" : "disable")"], timeout: 15)
    }

    // MARK: - Battery

    static func battery(serial: String) -> Battery? {
        guard let adb = ToolPaths.adb else { return nil }
        let output = Shell.run(adb, ["-s", serial, "shell", "dumpsys battery 2>/dev/null"])
        guard !output.isEmpty else { return nil }

        var level: Int?
        var charging = false
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("level:") {
                level = Int(trimmed.replacingOccurrences(of: "level:", with: "")
                    .trimmingCharacters(in: .whitespaces))
            } else if trimmed.hasPrefix("AC powered:") {
                // The Quest 3S reports the data cable as AC powered; USB powered
                // stays false even while it is charging.
                if trimmed.hasSuffix("true") { charging = true }
            } else if trimmed.hasPrefix("status:") {
                // 2 = charging, 5 = full
                let code = Int(trimmed.replacingOccurrences(of: "status:", with: "")
                    .trimmingCharacters(in: .whitespaces))
                if code == 2 || code == 5 { charging = true }
            }
        }
        guard let level else { return nil }
        return Battery(level: level, charging: charging)
    }

    // MARK: - Connectivity

    /// DNS is the cheapest end-to-end proof: the query is tunnelled through the
    /// Mac, so a successful lookup means gnirehtet's DNS relay is working.
    /// ICMP itself is not tunnelled by gnirehtet, so we only inspect the
    /// resolved address, not the ping result.
    static func selfTest(serial: String, host: String = "www.google.com") -> SelfTest {
        guard let adb = ToolPaths.adb else {
            return SelfTest(dnsOK: false, interfaceUp: false, rxBytes: 0, txBytes: 0)
        }
        let output = Shell.run(adb, [
            "-s", serial, "shell",
            "ping -c 1 -W 3 \(host) 2>&1 | head -2"
        ])
        let resolved = output.contains("(") && output.contains(")")
        let stats = tunnelStats(serial: serial)
        return SelfTest(
            dnsOK: resolved,
            interfaceUp: stats.interfaceUp,
            rxBytes: stats.rxBytes,
            txBytes: stats.txBytes
        )
    }
}
