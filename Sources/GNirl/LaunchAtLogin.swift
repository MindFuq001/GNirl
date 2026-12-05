import Foundation

/// Launch-at-login via a `LaunchAgent` in `~/Library/LaunchAgents`.
///
/// `SMAppService` would be the modern API, but it requires a signed (and for
/// distribution, notarized) bundle; GNirl ships ad-hoc signed, so a plain
/// LaunchAgent actually works for everyone.
@Observable
final class LaunchAtLogin {
    private(set) var enabled = false
    private(set) var errorMessage: String?

    private let label = "com.gnirl.app"

    private var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    init() {
        enabled = FileManager.default.fileExists(atPath: plistURL.path)
    }

    func setEnabled(_ on: Bool) {
        on ? install() : uninstall()
    }

    func toggle() {
        setEnabled(!enabled)
    }

    private func install() {
        let binary = Bundle.main.executablePath ?? Bundle.main.bundlePath
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [binary],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ProcessType": "Interactive"
        ]

        do {
            try FileManager.default.createDirectory(
                at: plistURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL)
            // Deliberately not bootstrapping: with RunAtLoad=true, launchd would
            // immediately start a *second* GNirl, and two supervisors fight over
            // gnirehtet's relay port. The agent takes effect at next login.
            errorMessage = nil
            enabled = true
        } catch {
            errorMessage = error.localizedDescription
            enabled = false
        }
    }

    private func uninstall() {
        _ = Shell.run("/bin/launchctl", ["bootout", "gui/\(getuid())", plistURL.path])
        try? FileManager.default.removeItem(at: plistURL)
        enabled = false
    }
}
