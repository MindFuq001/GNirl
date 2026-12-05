import AppKit

/// Append-only log on disk so a drop can be investigated after the app (or the
/// machine) restarted. The in-memory `lastLog` in `GnirehtetService` feeds the
/// UI; this mirrors it to `~/Library/Logs/GNirl/gnirl.log` with one rotation.
final class PersistentLog {
    static let shared = PersistentLog()

    private let queue = DispatchQueue(label: "com.gnirl.persistent-log", qos: .utility)
    private let directory: URL
    private let fileURL: URL
    private let rotatedURL: URL
    private let maxBytes: UInt64 = 2 * 1024 * 1024
    private var handle: FileHandle?

    var path: String { fileURL.path }

    private init() {
        let logs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/GNirl", isDirectory: true)
        directory = logs
        fileURL = logs.appendingPathComponent("gnirl.log")
        rotatedURL = logs.appendingPathComponent("gnirl.1.log")

        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        handle = try? FileHandle(forWritingTo: fileURL)
    }

    func write(_ line: String) {
        queue.async { [weak self] in
            guard let self else { return }
            let stamped = line.hasPrefix("[") ? line : Self.timestamp() + " " + line
            guard let data = (stamped + "\n").data(using: .utf8) else { return }

            if self.handle == nil {
                FileManager.default.createFile(atPath: self.fileURL.path, contents: nil)
                self.handle = try? FileHandle(forWritingTo: self.fileURL)
            }
            guard let handle = self.handle else { return }

            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                self.handle = nil
                return
            }
            self.rotateIfNeeded()
        }
    }

    private func rotateIfNeeded() {
        let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        guard size > maxBytes else { return }

        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(at: rotatedURL)
        try? FileManager.default.moveItem(at: fileURL, to: rotatedURL)
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        handle = try? FileHandle(forWritingTo: fileURL)
    }

    /// Reveal the log folder in Finder.
    func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: Date())
    }
}
