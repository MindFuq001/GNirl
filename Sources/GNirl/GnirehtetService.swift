import Foundation
import IOKit
import IOKit.pwr_mgt
import AppKit

@Observable
final class GnirehtetService {
    enum ConnectionState: CustomStringConvertible {
        case disconnected
        case connecting
        case connected(deviceSerial: String)
        case error(String)

        var description: String {
            switch self {
            case .disconnected: "Disconnected"
            case .connecting: "Connecting..."
            case .connected: "Connected"
            case .error(let msg): msg
            }
        }
    }

    private(set) var state: ConnectionState = .disconnected
    private(set) var connectionDuration: TimeInterval = 0
    private(set) var lastLog: [String] = []
    private(set) var reconnectCount: Int = 0

    private var gnirehtetProcess: Process?
    private var healthCheckTimer: Timer?
    private var keepaliveTimer: Timer?
    private var durationTimer: Timer?
    private var reconnectWorkItem: DispatchWorkItem?
    private var sleepAssertion: IOPMAssertionID = 0
    private var intentionalDisconnect = false
    private var targetSerial: String?
    private var startTime: Date?

    let gnirehtetPath = "/opt/homebrew/bin/gnirehtet"
    let adbPath = "/opt/homebrew/bin/adb"
    private let maxReconnectDelay: TimeInterval = 30
    private let baseReconnectDelay: TimeInterval = 2

    var autoReconnect = true {
        didSet {
            if !autoReconnect { reconnectWorkItem?.cancel() }
        }
    }

    var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: gnirehtetPath) &&
        FileManager.default.isExecutableFile(atPath: adbPath)
    }

    init() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemWillSleep),
            name: NSWorkspace.willSleepNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil)
    }

    deinit {
        disconnect()
        NotificationCenter.default.removeObserver(self)
    }

    func connect(to serial: String) {
        guard isInstalled else {
            state = .error("gnirehtet or adb not found")
            return
        }
        intentionalDisconnect = false
        targetSerial = serial
        reconnectCount = 0
        state = .connecting
        appendLog("Connecting to \(serial)...")
        startGnirehtet(serial: serial)
    }

    func disconnect() {
        intentionalDisconnect = true
        reconnectWorkItem?.cancel(); reconnectWorkItem = nil
        stopGnirehtet()
        stopAllTimers()
        allowSleep()
        state = .disconnected
        targetSerial = nil
        startTime = nil
        connectionDuration = 0
        appendLog("Disconnected")
    }

    // MARK: - Process Management

    private func startGnirehtet(serial: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gnirehtetPath)
        process.arguments = ["run", serial]

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if let line = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty {
                DispatchQueue.main.async { self?.appendLog(line) }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if let line = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty {
                DispatchQueue.main.async { self?.appendLog("[ERR] \(line)") }
            }
        }

        process.terminationHandler = { [weak self] p in
            DispatchQueue.main.async { self?.handleProcessExit(code: p.terminationStatus) }
        }

        do {
            try process.run()
            gnirehtetProcess = process
            state = .connected(deviceSerial: serial)
            startTime = Date()
            reconnectCount = 0
            startTimers()
            preventSleep()
            appendLog("gnirehtet running on \(serial)")
        } catch {
            state = .error("Failed to launch: \(error.localizedDescription)")
            appendLog("[ERROR] \(error.localizedDescription)")
        }
    }

    private func stopGnirehtet() {
        guard let process = gnirehtetProcess, process.isRunning else {
            gnirehtetProcess = nil
            return
        }
        let pid = process.processIdentifier
        // send SIGINT (gnirehtet expects Ctrl+C to clean up on device)
        kill(pid, SIGINT)
        DispatchQueue.global().async {
            for _ in 0..<30 {
                guard process.isRunning else { return }
                usleep(100_000)
            }
            process.terminate()
            usleep(500_000)
            if process.isRunning { kill(pid, SIGKILL) }
        }
        gnirehtetProcess = nil
    }

    private func handleProcessExit(code: Int32) {
        gnirehtetProcess = nil
        stopAllTimers()
        allowSleep()
        appendLog("gnirehtet exited (code \(code))")

        guard !intentionalDisconnect, targetSerial != nil else {
            state = .disconnected
            return
        }

        if autoReconnect {
            scheduleReconnect(reason: "Exit code \(code)")
        } else {
            state = .disconnected
        }
    }

    private func scheduleReconnect(reason: String) {
        guard let serial = targetSerial, !intentionalDisconnect, autoReconnect else { return }

        reconnectCount += 1
        let delay = min(baseReconnectDelay * pow(2, Double(reconnectCount - 1)), maxReconnectDelay)
        state = .error("Reconnecting in \(Int(delay))s...")
        appendLog("\(reason) — retry \(reconnectCount) in \(Int(delay))s")

        reconnectWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.intentionalDisconnect else { return }
            let output = self.shell("\(self.adbPath) devices 2>/dev/null")
            guard output.contains(serial) else {
                self.state = .error("Device disconnected")
                self.scheduleReconnect(reason: "Device not found")
                return
            }
            self.state = .connecting
            self.startGnirehtet(serial: serial)
        }
        reconnectWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - Timers

    private func startTimers() {
        healthCheckTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.checkHealth()
        }
        keepaliveTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            self?.sendKeepalive()
        }
        durationTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, let start = self.startTime else { return }
            self.connectionDuration = Date().timeIntervalSince(start)
        }
    }

    private func stopAllTimers() {
        healthCheckTimer?.invalidate(); healthCheckTimer = nil
        keepaliveTimer?.invalidate(); keepaliveTimer = nil
        durationTimer?.invalidate(); durationTimer = nil
    }

    private func checkHealth() {
        guard let process = gnirehtetProcess, !intentionalDisconnect, let serial = targetSerial else { return }
        
        if !process.isRunning {
            handleProcessExit(code: process.terminationStatus)
            return
        }
        
        let deviceCheck = shell("\(adbPath) devices 2>/dev/null")
        if !deviceCheck.contains(serial) {
            appendLog("Device \(serial) disconnected — killing gnirehtet")
            stopGnirehtet()
            handleProcessExit(code: 1)
        }
    }

    private func sendKeepalive() {
        guard let serial = targetSerial, !intentionalDisconnect else { return }
        shell("\(adbPath) -s \(serial) shell echo ping > /dev/null 2>&1")
    }

    // MARK: - Power

    private func preventSleep() {
        IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventSystemSleep as CFString,
            IOPMAssertionLevel(255),
            "GNirl reverse tethering" as CFString,
            &sleepAssertion)
    }

    private func allowSleep() {
        guard sleepAssertion != 0 else { return }
        IOPMAssertionRelease(sleepAssertion)
        sleepAssertion = 0
    }

    @objc private func systemWillSleep() {
        guard case .connected = state else { return }
        appendLog("System sleeping")
        stopGnirehtet()
        allowSleep()
    }

    @objc private func systemDidWake() {
        guard let serial = targetSerial, !intentionalDisconnect else { return }
        appendLog("System woke — reconnecting")
        startGnirehtet(serial: serial)
    }

    // MARK: - Helpers

    func appendLog(_ line: String) {
        let timestamp = DateFormatter.log.string(from: Date())
        lastLog.append("[\(timestamp)] \(line)")
        if lastLog.count > 500 { lastLog.removeFirst(lastLog.count - 500) }
    }

    func clearLog() { lastLog.removeAll() }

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

private extension DateFormatter {
    static let log: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}
