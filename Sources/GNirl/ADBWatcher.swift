import Foundation
import AppKit

@Observable
final class ADBWatcher {
    struct Device: Identifiable, Hashable {
        let serial: String
        let name: String
        let state: String
        var id: String { serial }
    }

    private(set) var devices: [Device] = []
    private(set) var errorMessage: String?
    private var timer: Timer?

    private let adbPath = "/opt/homebrew/bin/adb"
    private let gnirehtetPath = "/opt/homebrew/bin/gnirehtet"

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func refresh() {
        guard FileManager.default.isExecutableFile(atPath: adbPath) else {
            errorMessage = "adb not found at \(adbPath)"
            devices = []
            return
        }

        let output = shell("\(adbPath) devices -l")
        parse(output)
    }

    private func parse(_ output: String) {
        let lines = output.components(separatedBy: .newlines)
        var parsed: [Device] = []

        for line in lines where !line.isEmpty && !line.hasPrefix("List of") && !line.hasPrefix("*") {
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count >= 2 else { continue }

            let serial = String(parts[0])
            let state = String(parts[1])

            var name = serial
            for part in parts.dropFirst(2) {
                let p = String(part)
                if p.hasPrefix("model:") {
                    name = String(p.dropFirst(6)).replacingOccurrences(of: "_", with: " ")
                    break
                }
            }

            parsed.append(Device(serial: serial, name: name, state: state))
        }

        devices = parsed
        errorMessage = nil
    }

    @discardableResult
    func shell(_ command: String) -> String {
        let task = Process()
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        task.arguments = ["-c", command]
        task.launchPath = "/bin/zsh"
        task.environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]
        task.launch()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }
}
