import SwiftUI
import AppKit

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

/// Rolling throughput trace, newest on the right.
struct Sparkline: View {
    let values: [Double]

    var body: some View {
        GeometryReader { geo in
            Path { path in
                guard values.count > 1 else { return }
                let peak = max(values.max() ?? 1, 1)
                let stepX = geo.size.width / CGFloat(values.count - 1)
                for (index, value) in values.enumerated() {
                    let point = CGPoint(
                        x: CGFloat(index) * stepX,
                        y: geo.size.height * (1 - CGFloat(value / peak))
                    )
                    index == 0 ? path.move(to: point) : path.addLine(to: point)
                }
            }
            .stroke(Color.green.opacity(0.85), lineWidth: 1.5)
        }
        .frame(height: 18)
        .padding(.vertical, 1)
    }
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
            }

            if service.state.isConnected {
                Text("\(displayName) · \(service.state.serial ?? "")")
                    .font(.caption)
                    .foregroundColor(.secondary)
                HStack(spacing: 8) {
                    Text(durationString)
                    Text("↓ \(formatBytes(service.rxBytesPerSecond))/s")
                    Text("↑ \(formatBytes(service.txBytesPerSecond))/s")
                }
                .font(.caption2)
                .foregroundColor(.secondary)

                if service.rateHistory.count > 1 {
                    Sparkline(values: service.rateHistory)
                }

                if let latency = service.tunnelLatencyMs {
                    Text("RTT \(latency) ms")
                        .font(.caption2)
                        .foregroundColor(latency > 400 ? .orange : .secondary)
                }

                if let battery = service.deviceBattery {
                    Text("Battery \(battery.level)%\(battery.charging ? " · charging" : "")")
                        .font(.caption2)
                        .foregroundColor(battery.level < 20 && !battery.charging ? .orange : .secondary)
                }

                Text(service.tunnelVerified ? "Tunnel verified" : "Tunnel unverified")
                    .font(.caption2)
                    .foregroundColor(service.tunnelVerified ? .green : .orange)

                if service.reconnectCount > 0 {
                    Text("Reconnects: \(service.reconnectCount)")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var dotColor: Color {
        switch service.state {
        case .connected: .green
        case .connecting: .orange
        case .error: .red
        case .disconnected: .gray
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
