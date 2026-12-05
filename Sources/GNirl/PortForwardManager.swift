import Foundation

/// Manages `adb reverse` rules so macOS dev servers are reachable from the
/// headset over the USB cable.
///
/// This is independent of the tunnel: `adb reverse` works even while gnirehtet
/// is stopped, which makes it the right tool for hitting a local dev server
/// (Vite, Metro, an API) from inside the headset without exposing it to the
/// network.
@Observable
final class PortForwardManager {
    struct Rule: Identifiable, Hashable {
        let port: Int
        var id: Int { port }
    }

    private(set) var rules: [Rule] = []
    private(set) var errorMessage: String?

    /// `adb reverse` rules live in the adb daemon and are dropped on every
    /// cable replug or adb restart, so remember what the user asked for and
    /// re-issue it after each reconnect.
    private var desiredPorts: [Int] {
        get { (UserDefaults.standard.array(forKey: Self.key) as? [Int]) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: Self.key) }
    }

    private static let key = "gnirl.desiredPorts"
    /// gnirehtet's own reverse rule; removing it kills the tunnel.
    static let relayPort = 31416

    var onLog: ((String) -> Void)?

    func refresh(serial: String?) {
        guard let serial, let adb = ToolPaths.adb else {
            rules = []
            return
        }
        let output = Shell.run(adb, ["-s", serial, "reverse", "--list"])
        var ports: [Int] = []
        for line in output.components(separatedBy: .newlines) {
            // Lines look like: `UsbFfs tcp:3000 tcp:3000` for user rules, while
            // gnirehtet's own tunnel is `UsbFfs localabstract:gnirehtet
            // tcp:31416`. Only count rules that map a TCP port to a TCP port so
            // the relay is never listed (or removed) as a user forward.
            let tokens = line.split(separator: " ").map(String.init)
            guard tokens.count >= 3,
                  tokens[1].hasPrefix("tcp:"),
                  tokens[2].hasPrefix("tcp:") else { continue }
            if let port = Int(tokens[1].replacingOccurrences(of: "tcp:", with: "")),
               port != Self.relayPort {
                ports.append(port)
            }
        }
        rules = Array(Set(ports)).sorted().map { Rule(port: $0) }
        errorMessage = nil
    }

    @discardableResult
    func add(port: Int, serial: String?) -> Bool {
        guard let serial, let adb = ToolPaths.adb, (1...65535).contains(port),
              port != Self.relayPort else {
            errorMessage = port == Self.relayPort
                ? "Port \(Self.relayPort) belongs to gnirehtet"
                : "Invalid port"
            return false
        }
        let output = Shell.run(adb, ["-s", serial, "reverse", "tcp:\(port)", "tcp:\(port)"])
        let failed = output.lowercased().contains("error")
            || output.lowercased().contains("cannot")
            || output.lowercased().contains("failed")
        if failed {
            errorMessage = output.trimmingCharacters(in: .whitespacesAndNewlines)
            onLog?("Port forward \(port) failed: \(errorMessage ?? "")")
            return false
        }
        if !desiredPorts.contains(port) { desiredPorts.append(port) }
        onLog?("Forwarding Mac localhost:\(port) → \(serial)")
        refresh(serial: serial)
        return true
    }

    func remove(port: Int, serial: String?) {
        guard let serial, let adb = ToolPaths.adb else { return }
        Shell.run(adb, ["-s", serial, "reverse", "--remove", "tcp:\(port)"])
        desiredPorts.removeAll { $0 == port }
        onLog?("Removed port forward \(port)")
        refresh(serial: serial)
    }

    /// Re-apply saved forwards after a reconnect. Rules do not survive a replug.
    func reapply(serial: String?, log: Bool = true) {
        guard let serial, let adb = ToolPaths.adb else { return }
        for port in desiredPorts {
            Shell.run(adb, ["-s", serial, "reverse", "tcp:\(port)", "tcp:\(port)"])
        }
        if log, !desiredPorts.isEmpty {
            onLog?("Re-applied \(desiredPorts.count) port forward(s) on \(serial)")
        }
        refresh(serial: serial)
    }

    /// Removes only GNirl's own rules. `adb reverse --remove-all` would also
    /// delete gnirehtet's relay mapping and break the tunnel.
    func removeAll(serial: String?) {
        guard let serial, let adb = ToolPaths.adb else { return }
        for port in Set(rules.map(\.port) + desiredPorts) where port != Self.relayPort {
            Shell.run(adb, ["-s", serial, "reverse", "--remove", "tcp:\(port)"])
        }
        desiredPorts = []
        onLog?("Removed all port forwards")
        refresh(serial: serial)
    }
}
