import Foundation

/// Small synchronous process helper shared by the watcher and the service.
///
/// Reading with `readDataToEndOfFile()` looks harmless but hangs forever when a
/// child daemonizes and inherits the pipe's write end — exactly what `adb` does
/// when it starts its server. Every call here is bounded by a timeout and the
/// child is killed on expiry, so a wedged probe can never freeze the supervisor.
enum Shell {
    private final class Buffer {
        var data = Data()
        let lock = NSLock()
    }

    /// Semaphores over-release and crash, so the "we are done" signal must be
    /// idempotent — EOF and process exit can both arrive.
    private final class Once {
        private var done = false
        private let lock = NSLock()
        func perform(_ body: () -> Void) {
            lock.lock()
            if done { lock.unlock(); return }
            done = true
            lock.unlock()
            body()
        }
    }

    /// Run an executable directly with an argument vector (no shell involved).
    @discardableResult
    static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval = 10) -> String {
        let process = Process()
        let pipe = Pipe()
        let buffer = Buffer()
        let finished = DispatchSemaphore(value: 0)

        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        // stderr goes into the same pipe: callers need it to tell success from
        // failure (e.g. `adb reverse` prints "error: ..." on stderr and exits 1,
        // which used to look like a successful port forward).
        process.standardOutput = pipe
        process.standardError = pipe
        process.environment = environment()

        let once = Once()
        let signalDone = { once.perform { finished.signal() } }

        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                signalDone()
            } else {
                buffer.lock.lock()
                buffer.data.append(chunk)
                buffer.lock.unlock()
            }
        }

        process.terminationHandler = { _ in
            // The client is gone, but a daemonized grandchild (the adb server)
            // can hold the write end forever, so EOF may never arrive. Drain
            // briefly, then stop waiting instead of burning the full timeout.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) {
                signalDone()
            }
        }

        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            return ""
        }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            pipe.fileHandleForReading.readabilityHandler = nil
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        process.waitUntilExit()

        buffer.lock.lock()
        defer { buffer.lock.unlock() }
        return String(data: buffer.data, encoding: .utf8) ?? ""
    }

    /// Run a command through zsh. Only used for one-line convenience pipelines
    /// where the argument vector would be unreadable (e.g. `cmd | grep foo`).
    @discardableResult
    static func runZsh(_ command: String) -> String {
        run("/bin/zsh", ["-c", command])
    }

    /// A GUI app started by launchd gets a minimal environment; give children a
    /// PATH that covers both Homebrew prefixes so `gnirehtet` can find `adb`.
    static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let inherited = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let prefixes = "/opt/homebrew/bin:/usr/local/bin"
        env["PATH"] = inherited.contains("/opt/homebrew/bin") ? inherited : prefixes + ":" + inherited
        return env
    }
}
