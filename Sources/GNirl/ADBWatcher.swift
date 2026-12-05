import Foundation
import AppKit

@Observable
final class ADBWatcher {
    struct Device: Identifiable, Hashable {
        let serial: String
        let name: String
        let state: String
        let product: String?
        var id: String { serial }
        var isReady: Bool { state == "device" }
    }

    private(set) var devices: [Device] = []
    private(set) var errorMessage: String?
    private(set) var lastRefresh: Date?

    /// Called on the main thread after every poll with the current device list.
    var onChange: (([Device]) -> Void)?

    private var source: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.gnirl.adb-watcher", qos: .utility)
    private var polling = false

    func start() {
        guard source == nil else { return }
        refresh()
        // Dispatch source, not Timer: a `.default`-mode Timer stalls while a
        // menu-bar menu is open, which delays auto-connect.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 3, repeating: 3, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.refresh() }
        timer.resume()
        source = timer
    }

    func stop() {
        source?.cancel()
        source = nil
    }

    func readyDevices() -> [Device] {
        devices.filter(\.isReady)
    }

    /// Poll off the main thread: `adb` can block for seconds (or hit the shell
    /// timeout) and doing that on the main thread freezes the menu bar.
    private func refresh() {
        guard let adb = ToolPaths.adb else {
            errorMessage = "adb not found (install android-platform-tools)"
            devices = []
            onChange?(devices)
            return
        }
        guard !polling else { return }
        polling = true

        queue.async { [weak self] in
            guard let self else { return }
            let output = Shell.run(adb, ["devices", "-l"])
            DispatchQueue.main.async {
                self.polling = false
                self.parse(output)
                self.lastRefresh = Date()
                self.onChange?(self.devices)
            }
        }
    }

    private func parse(_ output: String) {
        var parsed: [Device] = []

        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty,
                  !trimmed.hasPrefix("List of"),
                  !trimmed.hasPrefix("*") else { continue }

            let tokens = trimmed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard tokens.count >= 2 else { continue }

            let serial = tokens[0]
            let state = tokens[1]

            // `adb devices -l` puts `product:x model:y device:z transport_id:n`
            // on one line. Search every token: splitting with a maxSplits limit
            // merges the trailing key/value pairs into a single token and the
            // model name is then never found (which is why the menu used to show
            // a bare serial like 340YC10GBS01FM instead of "Quest 3S").
            let product = tokens.first { $0.hasPrefix("product:") }?
                .replacingOccurrences(of: "product:", with: "")
            let model = tokens.first { $0.hasPrefix("model:") }?
                .replacingOccurrences(of: "model:", with: "")
                .replacingOccurrences(of: "_", with: " ")

            parsed.append(Device(
                serial: serial,
                name: model ?? product ?? serial,
                state: state,
                product: product
            ))
        }

        devices = parsed
        if parsed.isEmpty {
            errorMessage = nil
        } else if parsed.allSatisfy({ $0.state == "unauthorized" }) {
            errorMessage = "Device unauthorized — accept the USB debugging prompt on the device"
        } else if !parsed.contains(where: \.isReady), parsed.allSatisfy({ $0.state == "offline" }) {
            errorMessage = "Device offline — unplug and replug the cable"
        } else {
            errorMessage = nil
        }
    }
}
