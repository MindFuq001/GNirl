import SwiftUI
import AppKit

/// Colours for the status block. The menu is drawn by AppKit, so everything is
/// adaptive: a "dark navy" that reads well on the light menu would be invisible
/// in dark mode, so each colour carries a light and a dark variant.
enum Palette {
    private static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }

    /// Headline ink: near-black in light mode, near-white in dark mode.
    static let ink = dynamic(
        light: NSColor(calibratedRed: 0.09, green: 0.11, blue: 0.16, alpha: 1),
        dark: NSColor(calibratedRed: 0.94, green: 0.95, blue: 0.97, alpha: 1)
    )
    /// Dark navy for labels that should read as "brand" rather than plain text.
    static let navy = dynamic(
        light: NSColor(calibratedRed: 0.08, green: 0.19, blue: 0.45, alpha: 1),
        dark: NSColor(calibratedRed: 0.62, green: 0.78, blue: 1.00, alpha: 1)
    )
    /// Secondary values: dark gray, still comfortably readable.
    static let slate = dynamic(
        light: NSColor(calibratedRed: 0.29, green: 0.33, blue: 0.40, alpha: 1),
        dark: NSColor(calibratedRed: 0.72, green: 0.76, blue: 0.82, alpha: 1)
    )
    static let good = dynamic(
        light: NSColor(calibratedRed: 0.05, green: 0.45, blue: 0.24, alpha: 1),
        dark: NSColor(calibratedRed: 0.42, green: 0.85, blue: 0.58, alpha: 1)
    )
    static let warn = dynamic(
        light: NSColor(calibratedRed: 0.72, green: 0.36, blue: 0.02, alpha: 1),
        dark: NSColor(calibratedRed: 1.00, green: 0.72, blue: 0.31, alpha: 1)
    )
    static let bad = dynamic(
        light: NSColor(calibratedRed: 0.70, green: 0.10, blue: 0.10, alpha: 1),
        dark: NSColor(calibratedRed: 1.00, green: 0.45, blue: 0.42, alpha: 1)
    )
}

private func loadIcon(name: String) -> NSImage? {
    guard let url = Bundle.main.url(forResource: name, withExtension: "png"),
          let img = NSImage(contentsOf: url) else { return nil }
    img.isTemplate = false
    let size = NSSize(width: 20, height: 20)
    let resized = NSImage(size: size)
    resized.lockFocus()
    img.draw(in: NSRect(origin: .zero, size: size))
    resized.unlockFocus()
    return resized
}

private func defaultSymbolImage() -> NSImage {
    let config = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
    let img = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right", accessibilityDescription: nil)!
        .withSymbolConfiguration(config)!
    img.isTemplate = false
    return img
}

func formatBytes(_ bytes: Double) -> String {
    if bytes < 1024 { return String(format: "%.0f B", bytes) }
    if bytes < 1024 * 1024 { return String(format: "%.1f K", bytes / 1024) }
    if bytes < 1024 * 1024 * 1024 { return String(format: "%.1f M", bytes / (1024 * 1024)) }
    return String(format: "%.2f G", bytes / (1024 * 1024 * 1024))
}

/// One owner for the long-lived objects.
///
/// SwiftUI may construct the `App` struct more than once, so doing side effects
/// (starting timers, wiring callbacks) in `App.init` runs them twice: two
/// supervisors then both launch `gnirehtet run`, the second relay fails with
/// "address already in use", and each instance's health timers get torn down by
/// the other's process exit. A single shared model makes that impossible.
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let adb = ADBWatcher()
    let service = GnirehtetService()
    let ports = PortForwardManager()
    let launchAtLogin = LaunchAtLogin()

    private init() {
        Notifier.log = { [weak self] line in self?.service.appendLog(line) }
        adb.onChange = { [weak self] devices in self?.service.handleDevices(devices) }
        ports.onLog = { [weak self] line in self?.service.appendLog(line) }
        service.onConnected = { [weak self] serial in self?.ports.reapply(serial: serial) }
    }

    /// Called once by the app delegate after the single-instance check, so a
    /// duplicate launch exits before it can grab the relay port.
    func start() {
        adb.start()
    }
}

/// A second copy would launch its own `gnirehtet` and the two would keep
/// killing each other's relay, so refuse to run alongside another instance.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.gnirl.app"
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        guard !others.isEmpty else {
            // Must happen after NSApplication has finished launching: asking
            // UNUserNotificationCenter for authorization earlier is silently
            // ignored and the app never appears in Notification settings.
            Notifier.configure()
            AppModel.shared.start()
            return
        }
        AppModel.shared.service.appendLog("Another GNirl instance is already running — exiting")
        others.first?.activate()
        NSApplication.shared.terminate(nil)
    }
}

/// Rolling throughput trace.
///
/// SwiftUI `Path`/`Canvas` content is not drawn inside AppKit menu items (only
/// text and standard controls are), so the trace is built from block glyphs in
/// a monospaced Text — same information, and it actually appears in the menu.
func sparklineGlyphs(_ values: [Double], width: Int = 28) -> String {
    let levels = Array("▁▂▃▄▅▆▇█")
    guard !values.isEmpty else { return "" }

    var samples = values
    if samples.count > width {
        // Downsample by averaging buckets so the trace still spans the window.
        let bucket = Double(samples.count) / Double(width)
        samples = (0..<width).map { index in
            let lower = Int(Double(index) * bucket)
            let upper = min(samples.count, max(lower + 1, Int(Double(index + 1) * bucket)))
            let slice = samples[lower..<upper]
            return slice.reduce(0, +) / Double(slice.count)
        }
    }

    guard let peak = samples.max(), peak > 0 else {
        return String(repeating: levels[0], count: samples.count)
    }
    return String(samples.map { value in
        let step = Int((value / peak) * Double(levels.count - 1))
        return levels[max(0, min(levels.count - 1, step))]
    })
}

@main
struct TetheredApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var adb = AppModel.shared.adb
    @State private var service = AppModel.shared.service
    @State private var ports = AppModel.shared.ports
    @State private var launchAtLogin = AppModel.shared.launchAtLogin

    @Environment(\.openWindow) private var openWindow

    private var statusImageValue: NSImage {
        switch service.state {
        case .connected:
            loadIcon(name: "status_connected") ?? defaultSymbolImage()
        case .connecting:
            loadIcon(name: "status_connecting") ?? defaultSymbolImage()
        case .error:
            loadIcon(name: "status_error") ?? defaultSymbolImage()
        case .disconnected:
            loadIcon(name: "status_idle") ?? defaultSymbolImage()
        }
    }

    /// Compact live rate shown next to the menu bar icon.
    private var menuBarRate: String? {
        guard service.state.isConnected else { return nil }
        let total = service.rxBytesPerSecond + service.txBytesPerSecond
        guard total > 2048 else { return nil }
        return formatBytes(total)
    }

    var body: some Scene {
        MenuBarExtra {
            VStack {
                statusSection
                Divider()
                deviceSection
                Divider()
                settingsSection
                Divider()
                toolsSection
                Divider()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
            }
        } label: {
            HStack(spacing: 3) {
                Image(nsImage: statusImageValue)
                if let rate = menuBarRate {
                    Text(rate)
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                }
            }
        }
        .menuBarExtraStyle(.menu)

        Window("GNirl Log", id: "log") {
            LogView(service: service)
                .frame(minWidth: 520, minHeight: 320)
        }
        .windowResizability(.contentSize)

        Window("Port Forwards", id: "ports") {
            PortForwardView(manager: ports, service: service)
                .frame(minWidth: 420, minHeight: 260)
        }
        .windowResizability(.contentSize)
    }

    // MARK: - Status

    private var displayName: String {
        guard let serial = service.state.serial else { return "" }
        return adb.devices.first { $0.serial == serial }?.name ?? serial
    }

    @ViewBuilder
    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                Text(service.state.description)
                    .font(.headline)
                    .foregroundColor(stateColor)
            }

            if service.state.isConnected {
                Text("\(displayName) · \(service.state.serial ?? "")")
                    .font(.caption)
                    .foregroundColor(Palette.navy)
                HStack(spacing: 8) {
                    Text(durationString)
                        .foregroundColor(Palette.ink)
                    Text("↓ \(formatBytes(service.rxBytesPerSecond))/s")
                        .foregroundColor(Palette.slate)
                    Text("↑ \(formatBytes(service.txBytesPerSecond))/s")
                        .foregroundColor(Palette.slate)
                }
                .font(.caption2)

                if service.rateHistory.count > 1 {
                    Text(sparklineGlyphs(service.rateHistory))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundColor(Palette.navy)
                }

                if let latency = service.tunnelLatencyMs {
                    Text("RTT \(latency) ms")
                        .font(.caption2)
                        .foregroundColor(latency > 400 ? Palette.warn : Palette.slate)
                }

                if let battery = service.deviceBattery {
                    Text("Battery \(battery.level)%\(battery.charging ? " · charging" : "")")
                        .font(.caption2)
                        .foregroundColor(battery.level < 20 && !battery.charging ? Palette.warn : Palette.slate)
                }

                Text(service.tunnelVerified ? "Tunnel verified" : "Tunnel unverified")
                    .font(.caption2)
                    .foregroundColor(service.tunnelVerified ? Palette.good : Palette.warn)

                if service.reconnectCount > 0 {
                    Text("Reconnects: \(service.reconnectCount)")
                        .font(.caption2)
                        .foregroundColor(Palette.warn)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var dotColor: Color {
        switch service.state {
        case .connected: Palette.good
        case .connecting: Palette.warn
        case .error: Palette.bad
        case .disconnected: Palette.slate
        }
    }

    private var stateColor: Color {
        switch service.state {
        case .connected: Palette.ink
        case .connecting: Palette.navy
        case .error: Palette.bad
        case .disconnected: Palette.slate
        }
    }

    // MARK: - Devices

    @ViewBuilder
    private var deviceSection: some View {
        if !service.isInstalled {
            Text("gnirehtet & adb required")
                .font(.caption)
                .foregroundColor(.red)
            Button("Re-check tools") {
                ToolPaths.invalidate()
                service.appendLog("Re-checking adb/gnirehtet…")
            }
        } else if service.state.isConnected {
            Button("Disconnect", action: service.disconnect)
                .keyboardShortcut("d")
        } else if adb.readyDevices().isEmpty {
            Text(adb.errorMessage ?? "No Android devices detected")
                .font(.caption)
                .foregroundColor(.secondary)
        } else {
            ForEach(adb.readyDevices()) { device in
                Button {
                    service.connect(to: device.serial)
                } label: {
                    HStack {
                        Image(systemName: "visionpro")
                            .foregroundColor(.secondary)
                        Text(device.name)
                        Spacer()
                        Text(device.serial)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - Settings

    @ViewBuilder
    private var settingsSection: some View {
        Toggle("Auto-connect on plug-in", isOn: $service.autoConnect)
        Toggle("Auto-reconnect", isOn: $service.autoReconnect)
        Toggle("Keep headset awake", isOn: $service.keepAwake)
        Toggle("Disable device Wi-Fi while tethered", isOn: $service.disableDeviceWifi)
        Toggle("Notify on drop", isOn: $service.notifyOnDrop)
        Toggle("Launch at login", isOn: Binding(
            get: { launchAtLogin.enabled },
            set: { launchAtLogin.setEnabled($0) }
        ))
    }

    // MARK: - Tools

    @ViewBuilder
    private var toolsSection: some View {
        Button("Test Connection") { service.runSelfTest() }
            .disabled(!service.state.isConnected)

        Button("Port Forwards…") {
            ports.refresh(serial: service.state.serial ?? adb.readyDevices().first?.serial)
            openWindow(id: "ports")
        }

        Button("Open Log Window") { openWindow(id: "log") }
        Button("Reveal Log File") { service.revealLogFile() }

        if let serial = service.state.serial ?? adb.readyDevices().first?.serial {
            Button("Install APK on \(serial)") { service.installClient(on: serial) }
        }
    }

    // MARK: - Helpers

    private var durationString: String {
        let total = service.connectionDuration
        let hours = Int(total) / 3600
        let minutes = (Int(total) % 3600) / 60
        let seconds = Int(total) % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%02d:%02d", minutes, seconds)
    }
}

// MARK: - Log View

struct LogView: View {
    let service: GnirehtetService
    @State private var autoScroll = true

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Toggle("Auto-scroll", isOn: $autoScroll)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                Spacer()
                Button("Persistent Log") { service.revealLogFile() }
                    .controlSize(.small)
                Button("Copy All") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(service.lastLog.joined(separator: "\n"), forType: .string)
                }
                .controlSize(.small)
                Button("Clear") { service.clearLog() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    Text(service.lastLog.joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .id("log")
                }
                .onChange(of: service.lastLog.count) { _, _ in
                    if autoScroll {
                        withAnimation(.none) { proxy.scrollTo("log", anchor: .bottom) }
                    }
                }
            }
        }
    }
}

// MARK: - Port Forwards

struct PortForwardView: View {
    let manager: PortForwardManager
    let service: GnirehtetService

    @State private var portText = ""

    private var serial: String? {
        service.state.serial
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Expose macOS localhost ports to the headset over USB (`adb reverse`).")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                TextField("Port, e.g. 3000", text: $portText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 140)
                Button("Add") {
                    if let port = Int(portText.trimmingCharacters(in: .whitespaces)) {
                        manager.add(port: port, serial: serial)
                        portText = ""
                    }
                }
                .disabled(serial == nil)
                Spacer()
                Button("Remove All") { manager.removeAll(serial: serial) }
                    .disabled(manager.rules.isEmpty)
            }

            if manager.rules.isEmpty {
                Text(serial == nil ? "Connect a device first." : "No forwards yet.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                List(manager.rules) { rule in
                    HStack {
                        Text("localhost:\(rule.port)")
                            .font(.system(.body, design: .monospaced))
                        Spacer()
                        Button("Remove") { manager.remove(port: rule.port, serial: serial) }
                            .controlSize(.small)
                    }
                }
                .frame(minHeight: 120)
            }

            if let error = manager.errorMessage {
                Text(error).font(.caption).foregroundColor(.red)
            }
        }
        .padding(14)
        .onAppear {
            manager.onLog = { service.appendLog($0) }
            manager.refresh(serial: serial)
        }
    }
}
