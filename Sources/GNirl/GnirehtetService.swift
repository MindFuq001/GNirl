import Foundation
import IOKit
import IOKit.pwr_mgt
import AppKit

@Observable
final class GnirehtetService {
    enum ConnectionState: Equatable, CustomStringConvertible {
        case disconnected
        case connecting
        case connected(deviceSerial: String)
        case error(String)

        var description: String {
            switch self {
            case .disconnected: "Disconnected"
            case .connecting: "Connecting..."
            case .connected: "Connected"
            case .error(let message): message
            }
        }

        var serial: String? {
            if case .connected(let serial) = self { return serial }
            return nil
        }

        var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }
    }

    // MARK: - Published state

    private(set) var state: ConnectionState = .disconnected
    private(set) var connectionDuration: TimeInterval = 0
    private(set) var lastLog: [String] = []
    private(set) var reconnectCount: Int = 0
    private(set) var totalRxBytes: Int = 0
    private(set) var totalTxBytes: Int = 0
    private(set) var rxBytesPerSecond: Double = 0
    private(set) var txBytesPerSecond: Double = 0
    private(set) var tunnelVerified = false
    private(set) var deviceBattery: DeviceProbe.Battery?
    private(set) var headsetAwake: Bool?
    private(set) var isBusy = false
    private(set) var lastSerial: String?
    private(set) var tunnelLatencyMs: Int?
    /// Combined RX+TX bytes/s, newest last. Capped at five minutes of samples.
    private(set) var rateHistory: [Double] = []

    /// Fired after a successful connect, so integrations (port forwards) can be
    /// re-applied to a fresh adb session.
    var onConnected: ((String) -> Void)?

    // MARK: - Preferences (persisted)

    var autoReconnect: Bool {
        didSet { defaults.set(autoReconnect, forKey: Key.autoReconnect) }
    }
    var autoConnect: Bool {
        didSet { defaults.set(autoConnect, forKey: Key.autoConnect) }
    }
    var keepAwake: Bool {
        didSet {
            defaults.set(keepAwake, forKey: Key.keepAwake)
            guard let serial = targetSerial else { return }
            if keepAwake {
                savedStayOnValue = DeviceProbe.stayOnWhilePluggedIn(serial: serial)
                DeviceProbe.setStayAwake(serial: serial, enabled: true)
            } else {
                DeviceProbe.setStayAwake(serial: serial, enabled: false)
                DeviceProbe.restoreStayOnWhilePluggedIn(serial: serial, value: savedStayOnValue)
                savedStayOnValue = nil
            }
            appendLog(keepAwake ? "Headset stay-awake enabled" : "Headset stay-awake disabled")
        }
    }
    var notifyOnDrop: Bool {
        didSet { defaults.set(notifyOnDrop, forKey: Key.notifyOnDrop) }
    }
    /// Off by default: turning the radio off is a user-visible change to their
    /// device, so it is opt-in. Restored on disconnect, quit and next launch.
    var disableDeviceWifi: Bool {
        didSet {
            defaults.set(disableDeviceWifi, forKey: Key.disableDeviceWifi)
            guard let serial = targetSerial else { return }
            applyWifiPolicy(serial: serial)
        }
    }

    // MARK: - Private

    private enum Key {
        static let autoReconnect = "gnirl.autoReconnect"
        static let autoConnect = "gnirl.autoConnect"
        static let keepAwake = "gnirl.keepAwake"
        static let notifyOnDrop = "gnirl.notifyOnDrop"
        static let disableDeviceWifi = "gnirl.disableDeviceWifi"
        static let wifiDisabledByUs = "gnirl.wifiDisabledByUs"
        static let wifiDisabledSerial = "gnirl.wifiDisabledSerial"
        static let lastSerial = "gnirl.lastSerial"
    }

    private let defaults = UserDefaults.standard
    private let probeQueue = DispatchQueue(label: "com.gnirl.probe", qos: .utility)
    private let powerQueue = DispatchQueue(label: "com.gnirl.power", qos: .utility)

    private var gnirehtetProcess: Process?
    private var healthSource: DispatchSourceTimer?
    private var keepaliveSource: DispatchSourceTimer?
    private var durationSource: DispatchSourceTimer?
    private var powerSource: DispatchSourceTimer?
    private var reconnectWorkItem: DispatchWorkItem?
    private var sleepAssertion: IOPMAssertionID = 0

    private var intentionalDisconnect = false
    private var userDisconnected = false
    private var targetSerial: String?
    private var startTime: Date?

    private var probeInFlight = false
    private var badTunnelSamples = 0
    private var lastStats: DeviceProbe.TunnelStats?
    private var lastStatsDate: Date?
    private var lastStayAwakeAssertion: Date?
    private var lastHealthSummary: Date?
    private var consecutiveTunnelFailures = 0
    private var lastExitCode: Int32 = 0
    private var restartWorkItem: DispatchWorkItem?
    private var savedStayOnValue: Int?

    private let maxReconnectDelay: TimeInterval = 30
    private let baseReconnectDelay: TimeInterval = 2

    var gnirehtetPath: String? { ToolPaths.gnirehtet }
    var adbPath: String? { ToolPaths.adb }
    var isInstalled: Bool { ToolPaths.allInstalled }

    init() {
        autoReconnect = defaults.object(forKey: Key.autoReconnect) as? Bool ?? true
        autoConnect = defaults.object(forKey: Key.autoConnect) as? Bool ?? true
        keepAwake = defaults.object(forKey: Key.keepAwake) as? Bool ?? true
        notifyOnDrop = defaults.object(forKey: Key.notifyOnDrop) as? Bool ?? true
        disableDeviceWifi = defaults.object(forKey: Key.disableDeviceWifi) as? Bool ?? false
        lastSerial = defaults.string(forKey: Key.lastSerial)

        NotificationCenter.default.addObserver(
            self, selector: #selector(systemWillSleep),
            name: NSWorkspace.willSleepNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemDidWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillTerminate),
            name: NSApplication.willTerminateNotification, object: nil)

        restoreWifiIfWeDisabledIt()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Public API

    func connect(to serial: String) {
        guard isInstalled else {
            state = .error("gnirehtet or adb not found")
            appendLog("[ERROR] gnirehtet or adb not found — brew install gnirehtet")
            return
        }
        if state.isConnected, targetSerial == serial { return }

        // Never stack supervisors: cancel any pending reconnect/restart and
        // stop a live process before starting a new one.
        reconnectWorkItem?.cancel(); reconnectWorkItem = nil
        restartWorkItem?.cancel(); restartWorkItem = nil
        stopGnirehtet()
        stopAllTimers()

        intentionalDisconnect = false
        userDisconnected = false
        targetSerial = serial
        lastSerial = serial
        defaults.set(serial, forKey: Key.lastSerial)
        reconnectCount = 0
        badTunnelSamples = 0
        state = .connecting
        appendLog("Connecting to \(serial)...")
        startGnirehtet(serial: serial)
    }

    func disconnect() {
        intentionalDisconnect = true
        userDisconnected = true
        reconnectWorkItem?.cancel(); reconnectWorkItem = nil
        restartWorkItem?.cancel(); restartWorkItem = nil

        if let serial = targetSerial {
            DeviceProbe.setStayAwake(serial: serial, enabled: false)
            DeviceProbe.restoreStayOnWhilePluggedIn(serial: serial, value: savedStayOnValue)
            restoreWifiIfWeDisabledIt(serial: serial)
            savedStayOnValue = nil
        }
        stopGnirehtet()
        stopAllTimers()
        allowSleep()
        state = .disconnected
        targetSerial = nil
        startTime = nil
        connectionDuration = 0
        tunnelVerified = false
        rxBytesPerSecond = 0
        txBytesPerSecond = 0
        totalRxBytes = 0
        totalTxBytes = 0
        tunnelLatencyMs = nil
        rateHistory.removeAll()
        badTunnelSamples = 0
        lastStats = nil
        lastStatsDate = nil
        appendLog("Disconnected")
    }

    /// Called by the app whenever `ADBWatcher` sees a new device list.
    func handleDevices(_ devices: [ADBWatcher.Device]) {
        if let serial = lastSerial, !devices.contains(where: { $0.serial == serial }) {
            // Unplugged: forget the manual disconnect so a re-plug reconnects.
            userDisconnected = false
        }
        guard autoConnect, !userDisconnected, !intentionalDisconnect else { return }
        if state.isConnected || state == .connecting { return }
        // A reconnect/restart is already in flight: starting another process
        // here would bind the relay port twice and kill the good tunnel.
        guard gnirehtetProcess == nil, reconnectWorkItem == nil, restartWorkItem == nil else { return }
        let ready = devices.filter { $0.isReady }
        guard !ready.isEmpty else { return }
        let serial = lastSerial.flatMap { remembered in
            ready.contains { $0.serial == remembered } ? remembered : nil
        } ?? (ready.count == 1 ? ready[0].serial : nil)
        guard let serial else { return }
        appendLog("Auto-connect: \(serial) appeared")
        connect(to: serial)
    }

    func installClient(on serial: String) {
        guard let gnirehtet = gnirehtetPath else { return }
        isBusy = true
        appendLog("Installing gnirehtet client on \(serial)...")
        probeQueue.async {
            let output = Shell.run(gnirehtet, ["install", serial], timeout: 180)
            DispatchQueue.main.async {
                self.isBusy = false
                let ok = output.contains("Success")
                self.appendLog(ok ? "APK installed on \(serial)" : "APK install failed: \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
    }

    /// End-to-end check: DNS through the tunnel plus a counter delta, so "it
    /// says connected" is replaced by "traffic actually moved".
    func runSelfTest() {
        guard let serial = targetSerial ?? lastSerial else {
            appendLog("Self-test: no device selected")
            return
        }
        isBusy = true
        appendLog("Self-test on \(serial)...")
        probeQueue.async {
            let before = DeviceProbe.tunnelStats(serial: serial)
            let result = DeviceProbe.selfTest(serial: serial)
            let after = DeviceProbe.tunnelStats(serial: serial)
            DispatchQueue.main.async {
                self.isBusy = false
                let moved = after.txBytes > before.txBytes || after.rxBytes > before.rxBytes
                self.appendLog("Self-test: dns=\(result.dnsOK ? "ok" : "FAIL") iface=\(result.interfaceUp ? "up" : "DOWN") traffic=\(moved ? "flowing" : "stalled")")
                let healthy = result.dnsOK && result.interfaceUp && moved
                self.tunnelVerified = healthy
                if self.notifyOnDrop {
                    Notifier.post(
                        title: healthy ? "GNirl: tunnel OK" : "GNirl: tunnel problem",
                        body: healthy
                            ? "\(serial) is routing through your Mac."
                            : "DNS \(result.dnsOK ? "ok" : "failing"), interface \(result.interfaceUp ? "up" : "down"), traffic \(moved ? "flowing" : "stalled")."
                    )
                }
            }
        }
    }

    // MARK: - Process management

    private func startGnirehtet(serial: String) {
        guard let gnirehtet = gnirehtetPath else {
            state = .error("gnirehtet not found")
            return
        }

        clearStaleRelay()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: gnirehtet)
        process.arguments = ["run", serial]
        process.environment = Shell.environment()

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let line = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty else { return }
            DispatchQueue.main.async { self?.appendLog(line) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let line = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty else { return }
            DispatchQueue.main.async { self?.appendLog("[ERR] \(line)") }
        }

        process.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                guard let self else { return }
                // Only the currently-owned process may drive state and timers.
                // A superseded process exiting (e.g. because a second relay
                // grabbed the port) used to tear down the live supervisor.
                guard self.gnirehtetProcess === finished else { return }
                self.lastExitCode = finished.terminationStatus
                self.handleProcessExit(code: self.lastExitCode)
            }
        }

        do {
            try process.run()
            gnirehtetProcess = process
            state = .connected(deviceSerial: serial)
            startTime = Date()
            badTunnelSamples = 0
            consecutiveTunnelFailures = 0
            lastStats = nil
            lastStatsDate = nil
            startTimers()
            preventSleep()
            if keepAwake {
                if savedStayOnValue == nil { savedStayOnValue = DeviceProbe.stayOnWhilePluggedIn(serial: serial) }
                DeviceProbe.setStayAwake(serial: serial, enabled: true)
            }
            applyWifiPolicy(serial: serial)
            appendLog("gnirehtet running on \(serial)")
            onConnected?(serial)
            Notifier.post(title: "GNirl connected", body: "\(serial) is reverse tethering through your Mac.")
        } catch {
            state = .error("Failed to launch: \(error.localizedDescription)")
            appendLog("[ERROR] \(error.localizedDescription)")
        }
    }

    /// A gnirehtet left over from a crash (or a previous app instance) keeps
    /// port 31416 bound, so the next `gnirehtet run` dies with
    /// "Address already in use (os error 48)". Kill only listeners on our relay
    /// port whose command is gnirehtet — never anything else.
    private func clearStaleRelay() {
        let pids = Shell.run("/usr/sbin/lsof", ["-nP", "-iTCP:31416", "-sTCP:LISTEN", "-t"])
            .split(whereSeparator: \.isNewline)
        for text in pids {
            guard let pid = Int32(text.trimmingCharacters(in: .whitespaces)) else { continue }
            if pid == gnirehtetProcess?.processIdentifier { continue }
            let command = Shell.run("/bin/ps", ["-o", "command=", "-p", "\(pid)"]).lowercased()
            guard command.contains("gnirehtet") else { continue }
            let result = kill(pid, SIGKILL)
            appendLog(result == 0
                ? "Killed stale gnirehtet holding port 31416 (pid \(pid))"
                : "Could not kill stale gnirehtet (pid \(pid), errno \(errno))")
        }
    }

    private func stopGnirehtet() {
        guard let process = gnirehtetProcess, process.isRunning else {
            gnirehtetProcess = nil
            return
        }
        let pid = process.processIdentifier
        // Drop our reference first: the termination handler only acts when it
        // still owns the process, so this makes the stop intentional.
        gnirehtetProcess = nil
        // SIGINT lets gnirehtet tear the tunnel down on the device; SIGKILL
        // leaves the phone with a stale VPN.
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
        tunnelVerified = false
        rxBytesPerSecond = 0
        txBytesPerSecond = 0
        appendLog("gnirehtet exited (code \(code))")

        guard !intentionalDisconnect, targetSerial != nil else {
            state = .disconnected
            return
        }

        let lifetime = startTime.map { Date().timeIntervalSince($0) } ?? .infinity
        if notifyOnDrop, lifetime > 5 {
            Notifier.post(title: "GNirl: tunnel dropped", body: "gnirehtet exited (code \(code)); reconnecting.")
        }

        if autoReconnect {
            scheduleReconnect(reason: "Exit code \(code)")
        } else {
            state = .error("Dropped (code \(code))")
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
            self.reconnectWorkItem = nil
            let adb = ToolPaths.adb.map { Shell.run($0, ["devices"]) } ?? ""
            guard adb.contains(serial) else {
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

    /// The host process can be alive while the device-side VPN is dead or
    /// blackholed. Tear both sides down and start over instead of pretending
    /// everything is fine.
    private func restartTunnel(reason: String) {
        guard let serial = targetSerial, !intentionalDisconnect else { return }
        appendLog("Tunnel unhealthy (\(reason)) — restarting")
        if notifyOnDrop {
            Notifier.post(title: "GNirl: tunnel restarting", body: reason)
        }
        stopGnirehtet()
        stopAllTimers()
        tunnelVerified = false
        state = .connecting

        if let adb = ToolPaths.adb {
            Shell.run(adb, ["-s", serial, "shell", "am force-stop com.genymobile.gnirehtet"])
        }

        restartWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.intentionalDisconnect else { return }
            self.restartWorkItem = nil
            self.startGnirehtet(serial: serial)
        }
        restartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    // MARK: - Timers

    /// Supervisor timers run as GCD dispatch sources, not `Timer`s.
    ///
    /// A `Timer` on the main run loop only fires while that loop is in a runnable
    /// mode; with a busy file-descriptor source (gnirehtet's pipes) and menu
    /// tracking, the repeat timer was starved and the health check silently
    /// stopped after its first tick. Dispatch sources fire regardless of run
    /// loop mode.
    private func startTimers() {
        stopAllTimers()

        healthSource = scheduleTimer(5) { [weak self] in self?.healthTick() }
        keepaliveSource = scheduleTimer(10) { [weak self] in self?.sendKeepalive() }
        durationSource = scheduleTimer(1) { [weak self] in
            guard let self, let start = self.startTime else { return }
            self.connectionDuration = Date().timeIntervalSince(start)
        }
        powerSource = scheduleTimer(30) { [weak self] in self?.powerTick() }

        appendLog("Supervisor timers started")
    }

    private func scheduleTimer(_ interval: TimeInterval, _ handler: @escaping () -> Void) -> DispatchSourceTimer {
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(500))
        source.setEventHandler(handler: handler)
        source.resume()
        return source
    }

    private func stopAllTimers() {
        healthSource?.cancel(); healthSource = nil
        keepaliveSource?.cancel(); keepaliveSource = nil
        durationSource?.cancel(); durationSource = nil
        powerSource?.cancel(); powerSource = nil
    }

    private func sendKeepalive() {
        guard let serial = targetSerial, !intentionalDisconnect, let adb = ToolPaths.adb else { return }
        probeQueue.async {
            Shell.run(adb, ["-s", serial, "shell", "echo ping"])
        }
    }

    private func healthTick() {
        guard !probeInFlight,
              let process = gnirehtetProcess,
              let serial = targetSerial else { return }

        probeInFlight = true
        // `terminationStatus` raises NSInvalidArgumentException ("task still
        // running") and that aborts the process — only read it after exit.
        let isRunning = process.isRunning

        probeQueue.async { [weak self] in
            guard let self else { return }
            let adb = ToolPaths.adb
            let devicesOutput = adb.map { Shell.run($0, ["devices"]) } ?? ""
            let stats = DeviceProbe.tunnelStats(serial: serial)
            let vpnUp = stats.interfaceUp || DeviceProbe.vpnServiceRunning(serial: serial)

            DispatchQueue.main.async {
                self.probeInFlight = false
                self.applyHealth(
                    isRunning: isRunning,
                    devicesOutput: devicesOutput,
                    stats: stats,
                    vpnUp: vpnUp,
                    serial: serial
                )
            }
        }
    }

    private func applyHealth(
        isRunning: Bool,
        devicesOutput: String,
        stats: DeviceProbe.TunnelStats,
        vpnUp: Bool,
        serial: String
    ) {
        guard !intentionalDisconnect else { return }

        if !isRunning {
            // The termination handler normally owns this transition; only take
            // over if it has not run yet. Reading the status here is safe
            // because the task is no longer running.
            handleProcessExit(code: lastExitCode)
            return
        }

        guard devicesOutput.contains(serial) else {
            appendLog("Device \(serial) disconnected — killing gnirehtet")
            stopGnirehtet()
            handleProcessExit(code: 1)
            return
        }

        updateThroughput(with: stats)

        if !stats.interfaceUp || !vpnUp {
            badTunnelSamples += 1
            tunnelVerified = false
            appendLog("Device VPN not up (sample \(badTunnelSamples)/2)")
            if badTunnelSamples >= 2 {
                badTunnelSamples = 0
                consecutiveTunnelFailures += 1
                if consecutiveTunnelFailures > 3 {
                    appendLog("Tunnel restarts exhausted — giving up, check the device")
                    if notifyOnDrop {
                        Notifier.post(
                            title: "GNirl: tunnel keeps failing",
                            body: "Four restarts in a row did not bring the device VPN up."
                        )
                    }
                    stopGnirehtet()
                    stopAllTimers()
                    allowSleep()
                    state = .error("Tunnel failing — check device")
                    return
                }
                restartTunnel(reason: "device VPN not running")
            }
        } else {
            badTunnelSamples = 0
            consecutiveTunnelFailures = 0
            tunnelVerified = true
            // Only a connection that actually lasted counts as recovered;
            // otherwise a client that dies instantly would reset the backoff
            // and hot-loop at the base delay forever.
            if let start = startTime, Date().timeIntervalSince(start) > 60 {
                reconnectCount = 0
            }
            let stale = lastHealthSummary.map { Date().timeIntervalSince($0) > 30 } ?? true
            if stale {
                lastHealthSummary = Date()
                appendLog(String(
                    format: "Health: iface=up vpn=up ↓%.1f KB/s ↑%.1f KB/s",
                    rxBytesPerSecond / 1024,
                    txBytesPerSecond / 1024
                ))
            }
        }
    }

    private func powerTick() {
        guard let serial = targetSerial else { return }

        // Its own queue: sharing `probeQueue` meant a health probe running at
        // the same moment silently skipped the battery/wakefulness update.
        powerQueue.async { [weak self] in
            guard let self else { return }
            let battery = DeviceProbe.battery(serial: serial)
            let awake = DeviceProbe.isAwake(serial: serial)
            let latency = DeviceProbe.tunnelLatency(serial: serial)
            DispatchQueue.main.async {
                self.deviceBattery = battery
                self.headsetAwake = awake
                self.tunnelLatencyMs = latency

                // Android resets this on reboot or when the VPN restarts.
                if self.keepAwake, awake == false {
                    let stale = self.lastStayAwakeAssertion.map { Date().timeIntervalSince($0) > 60 } ?? true
                    if stale {
                        self.lastStayAwakeAssertion = Date()
                        DeviceProbe.setStayAwake(serial: serial, enabled: true)
                        self.appendLog("Headset dozing — re-applying stay-awake")
                    }
                }
            }
        }
    }

    private func updateThroughput(with stats: DeviceProbe.TunnelStats) {
        let now = Date()
        defer { lastStats = stats; lastStatsDate = now }

        guard let previous = lastStats, let previousDate = lastStatsDate else { return }
        let elapsed = now.timeIntervalSince(previousDate)
        guard elapsed > 0.5 else { return }

        let rxDelta = max(0, stats.rxBytes - previous.rxBytes)
        let txDelta = max(0, stats.txBytes - previous.txBytes)
        // A counter reset (VPN restart) must not produce a fake spike.
        if stats.rxBytes < previous.rxBytes || stats.txBytes < previous.txBytes {
            rxBytesPerSecond = 0
            txBytesPerSecond = 0
        } else {
            rxBytesPerSecond = Double(rxDelta) / elapsed
            txBytesPerSecond = Double(txDelta) / elapsed
        }
        totalRxBytes = stats.rxBytes
        totalTxBytes = stats.txBytes

        rateHistory.append(rxBytesPerSecond + txBytesPerSecond)
        if rateHistory.count > 60 { rateHistory.removeFirst(rateHistory.count - 60) }
    }

    // MARK: - Power

    private func preventSleep() {
        // restartTunnel() re-enters here; creating a second assertion would
        // overwrite the ID and leak the first one, so sleep would stay blocked
        // after Disconnect.
        guard sleepAssertion == 0 else { return }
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
        guard state.isConnected else { return }
        appendLog("System sleeping")
        stopGnirehtet()
        stopAllTimers()
        allowSleep()
    }

    @objc private func systemDidWake() {
        guard let serial = targetSerial, !intentionalDisconnect else { return }
        guard gnirehtetProcess == nil,
              reconnectWorkItem == nil,
              restartWorkItem == nil else { return }
        appendLog("System woke — reconnecting")
        startGnirehtet(serial: serial)
    }

    @objc private func appWillTerminate() {
        if let serial = targetSerial {
            DeviceProbe.setStayAwake(serial: serial, enabled: false)
            DeviceProbe.restoreStayOnWhilePluggedIn(serial: serial, value: savedStayOnValue)
            restoreWifiIfWeDisabledIt(serial: serial)
            savedStayOnValue = nil
        }
    }

    // MARK: - Wi-Fi policy

    private func applyWifiPolicy(serial: String) {
        guard disableDeviceWifi else {
            restoreWifiIfWeDisabledIt(serial: serial)
            return
        }

        // Claim ownership *before* issuing the change. The previous order read
        // the radio state first, so a restore still in flight made the guard
        // skip the claim and left Wi-Fi off with no flag — i.e. the toggle could
        // no longer turn it back on.
        defaults.set(true, forKey: Key.wifiDisabledByUs)
        defaults.set(serial, forKey: Key.wifiDisabledSerial)

        guard DeviceProbe.wifiEnabled(serial: serial) != false else { return }
        DeviceProbe.setWifi(serial: serial, enabled: false)

        // Android tears the VpnService down and back up on a radio change, so
        // verify instead of assuming the tunnel survived.
        if DeviceProbe.wifiEnabled(serial: serial) == false {
            appendLog("Device Wi-Fi disabled while tethered")
        } else {
            appendLog("Could not disable device Wi-Fi")
        }
    }

    /// Never leave the user's radio off: restore on disconnect, on quit, and on
    /// the next launch after a crash (the flag is persisted for exactly that).
    private func restoreWifiIfWeDisabledIt(serial: String? = nil) {
        guard defaults.bool(forKey: Key.wifiDisabledByUs) else { return }
        guard let device = serial ?? defaults.string(forKey: Key.wifiDisabledSerial) else {
            defaults.set(false, forKey: Key.wifiDisabledByUs)
            return
        }

        DeviceProbe.setWifi(serial: device, enabled: true)
        if DeviceProbe.wifiEnabled(serial: device) == true {
            appendLog("Device Wi-Fi restored")
            defaults.set(false, forKey: Key.wifiDisabledByUs)
            defaults.removeObject(forKey: Key.wifiDisabledSerial)
        } else {
            // Keep the flag so the next connect/launch retries the restore.
            appendLog("Device Wi-Fi restore did not take — will retry")
        }
    }

    // MARK: - Logging

    func appendLog(_ line: String) {
        let stamp = DateFormatter.log.string(from: Date())
        let entry = "[\(stamp)] \(line)"
        if Thread.isMainThread {
            lastLog.append(entry)
            if lastLog.count > 500 { lastLog.removeFirst(lastLog.count - 500) }
            PersistentLog.shared.write(entry)
        } else {
            // Append and persist once, on main — the old version also wrote the
            // disk copy here, duplicating every background line.
            DispatchQueue.main.async { [weak self] in self?.appendLog(line) }
        }
    }

    func clearLog() { lastLog.removeAll() }
    func revealLogFile() { PersistentLog.shared.revealInFinder() }
}

private extension DateFormatter {
    static let log: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

