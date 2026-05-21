import SwiftUI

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

@main
struct TetheredApp: App {
    @State private var adb = ADBWatcher()
    @State private var service = GnirehtetService()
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

    var body: some Scene {
        MenuBarExtra {
            VStack {
                statusSection
                Divider()
                deviceSection
                Divider()
                settingsSection
                Divider()
                actionsSection
            }
            .task {
                adb.start()
            }
            .onDisappear {
                adb.stop()
            }
        } label: {
            Image(nsImage: statusImageValue)
        }
        .menuBarExtraStyle(.menu)

        Window("Tethered Log", id: "log") {
            LogView(service: service)
                .frame(minWidth: 460, minHeight: 280)
        }
        .windowResizability(.contentSize)
    }

    // MARK: - Status

    @ViewBuilder
    private var statusSection: some View {
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                Text(service.state.description)
                    .font(.headline)
            }
            if case .connected(let serial) = service.state {
                Text(serial)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(durationString)
                    .font(.caption2)
                    .foregroundColor(.secondary)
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
        } else if case .connected = service.state {
            Button("Disconnect", action: service.disconnect)
                .keyboardShortcut("d")
        } else if adb.devices.filter({ $0.state == "device" }).isEmpty {
            Text(adb.errorMessage ?? "No Android devices detected")
                .font(.caption)
                .foregroundColor(.secondary)
        } else {
            ForEach(adb.devices.filter { $0.state == "device" }) { device in
                Button {
                    service.connect(to: device.serial)
                } label: {
                    HStack {
                        Image(systemName: "iphone")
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
        Toggle(isOn: $service.autoReconnect) {
            Text("Auto-reconnect")
        }

        Button("Open Log Window") {
            openWindow(id: "log")
        }
    }

    // MARK: - Actions

    @ViewBuilder
    private var actionsSection: some View {
        if !(adb.devices.filter { $0.state == "device" }).isEmpty {
            Button("Install APK on Device") {
                installAPK()
            }
        }

        Divider()

        Button("Quit") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    // MARK: - Helpers

    private var durationString: String {
        let t = service.connectionDuration
        let h = Int(t) / 3600
        let m = (Int(t) % 3600) / 60
        let s = Int(t) % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }

    private func installAPK() {
        guard let device = adb.devices.first(where: { $0.state == "device" }) else { return }
        service.appendLog("Installing APK on \(device.serial)...")
        service.shell("\(service.gnirehtetPath) install \(device.serial)")
        service.appendLog("APK installed on \(device.name)")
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
                Button("Copy All") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(service.lastLog.joined(separator: "\n"), forType: .string)
                }
                .controlSize(.small)
                Button("Clear") {
                    service.clearLog()
                }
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
