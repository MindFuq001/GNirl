import Foundation

/// Resolves the external tools GNirl depends on.
///
/// Hardcoding `/opt/homebrew/bin` only works on Apple Silicon Macs with a stock
/// Homebrew install. Intel Macs use `/usr/local`, some users install
/// platform-tools by hand or via MacPorts, and a GUI app launched by launchd
/// does not inherit the user's shell `PATH`. This resolves in that order of
/// likelihood and falls back to asking the login shell.
enum ToolPaths {
    private static let candidateDirectories = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
        "/opt/local/bin",
        NSString(string: "~/.local/bin").expandingTildeInPath,
        NSString(string: "~/Library/Android/sdk/platform-tools").expandingTildeInPath,
        NSString(string: "~/Applications/platform-tools").expandingTildeInPath
    ]

    private static var cache: [String: String] = [:]
    private static let cacheLock = NSLock()

    static var adb: String? { resolve("adb") }
    static var gnirehtet: String? { resolve("gnirehtet") }

    /// Both tools required for the app to do anything at all.
    static var allInstalled: Bool { adb != nil && gnirehtet != nil }

    static func resolve(_ name: String) -> String? {
        cacheLock.lock()
        defer { cacheLock.unlock() }

        if let cached = cache[name], FileManager.default.isExecutableFile(atPath: cached) {
            return cached
        }
        cache.removeValue(forKey: name)

        for directory in candidateDirectories {
            let candidate = directory + "/" + name
            if FileManager.default.isExecutableFile(atPath: candidate) {
                cache[name] = candidate
                return candidate
            }
        }

        // Last resort: ask a login shell (picks up version managers and custom PATHs).
        if let viaShell = loginShellLookup(name) {
            cache[name] = viaShell
            return viaShell
        }
        return nil
    }

    /// Forget cached paths so the next lookup re-scans the filesystem. Used by
    /// the "Re-check tools" action after the user installs something.
    static func invalidate() {
        cacheLock.lock()
        cache.removeAll()
        cacheLock.unlock()
    }

    private static func loginShellLookup(_ name: String) -> String? {
        let output = Shell.runZsh("command -v \(name) 2>/dev/null").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty, FileManager.default.isExecutableFile(atPath: output) else { return nil }
        return output
    }
}
