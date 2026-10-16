import Darwin
import Foundation

/// Runs a command through the user's login shell (`/bin/zsh -lc`) in its own
/// process group and streams stdout/stderr line by line.
///
/// Foundation's `Process` can't put the child in a new process group, so a
/// SIGTERM would only reach zsh and leave eas/gradle/xcodebuild running. We use
/// `posix_spawn` with `POSIX_SPAWN_SETPGROUP` and signal the whole group instead.
final class ScriptProcess: @unchecked Sendable {
    enum Stream: Sendable { case stdout, stderr }

    enum Termination: Sendable, Equatable {
        case exited(Int32)
        case signaled(Int32)

        init(rawStatus s: Int32) {
            let signal = s & 0x7f
            self = signal == 0 ? .exited((s >> 8) & 0xff) : .signaled(signal)
        }

        var succeeded: Bool { self == .exited(0) }

        var description: String {
            switch self {
            case .exited(let code): "exit \(code)"
            case .signaled(let sig): "signal \(sig)"
            }
        }
    }

    let pid: pid_t

    private init(pid: pid_t) { self.pid = pid }

    /// SIGTERM the process group, then SIGKILL it if it's still alive after `grace`.
    func terminate(grace: Duration = .seconds(10)) {
        let pid = pid
        kill(-pid, SIGTERM)
        Task.detached {
            try? await Task.sleep(for: grace)
            if kill(-pid, 0) == 0 { kill(-pid, SIGKILL) }
        }
    }

    static func launch(
        command: String,
        directory: String,
        environment: [String: String],
        onLine: @escaping @Sendable (Stream, String) -> Void,
        onExit: @escaping @Sendable (Termination) -> Void
    ) throws -> ScriptProcess {
        var outFDs: [Int32] = [-1, -1]
        var errFDs: [Int32] = [-1, -1]
        guard pipe(&outFDs) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard pipe(&errFDs) == 0 else {
            close(outFDs[0]); close(outFDs[1])
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outFDs[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errFDs[1], 2)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // New process group (pgid = child pid); only the dup2'd fds are inherited;
        // default signal handling and an empty mask, whatever the GUI app has set.
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attr, Int16(flags))
        posix_spawnattr_setpgroup(&attr, 0)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)

        let script = "\(Shell.prelude)\ncd \(Shell.quote(directory)) && \(command)"
        let argv = ["/bin/zsh", "-lc", script]
        let envp = environment.map { "\($0.key)=\($0.value)" }

        var pid: pid_t = 0
        let rc = withCStringArray(argv) { argvPtr in
            withCStringArray(envp) { envPtr in
                posix_spawn(&pid, "/bin/zsh", &actions, &attr, argvPtr, envPtr)
            }
        }
        close(outFDs[1])
        close(errFDs[1])
        guard rc == 0 else {
            close(outFDs[0]); close(errFDs[0])
            throw POSIXError(.init(rawValue: rc) ?? .EIO)
        }

        let childPID = pid
        let readers = DispatchGroup()
        for (fd, stream) in [(outFDs[0], Stream.stdout), (errFDs[0], Stream.stderr)] {
            readers.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                readLines(fd: fd) { onLine(stream, $0) }
                close(fd)
                readers.leave()
            }
        }
        DispatchQueue.global(qos: .utility).async {
            var status: Int32 = 0
            while waitpid(childPID, &status, 0) == -1 && errno == EINTR {}
            // A grandchild (e.g. a daemon) may still hold the pipes; don't wait forever.
            _ = readers.wait(timeout: .now() + 3)
            onExit(Termination(rawStatus: status))
        }
        return ScriptProcess(pid: childPID)
    }

    struct Captured: Sendable {
        var termination: Termination
        var stdout: String
        var stderr: String
    }

    /// Run to completion and collect the output (for read-only commands).
    /// Cancelling the calling task terminates the process group.
    static func capture(command: String, directory: String, environment: [String: String]) async throws -> Captured {
        let collector = Collector()
        let handle = Handle()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                do {
                    let process = try launch(
                        command: command, directory: directory, environment: environment,
                        onLine: { stream, line in collector.append(stream, line) },
                        onExit: { termination in
                            let (out, err) = collector.text()
                            continuation.resume(returning: Captured(termination: termination, stdout: out, stderr: err))
                        })
                    handle.set(process)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            handle.terminate()
        }
    }

    /// Lets the cancellation handler reach a process that may not have started yet.
    private final class Handle: @unchecked Sendable {
        private let lock = NSLock()
        private var process: ScriptProcess?
        private var cancelled = false
        func set(_ p: ScriptProcess) {
            let cancelNow = lock.withLock { process = p; return cancelled }
            if cancelNow { p.terminate(grace: .seconds(2)) }
        }
        func terminate() {
            let p = lock.withLock { cancelled = true; return process }
            p?.terminate(grace: .seconds(2))
        }
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var out: [String] = []
        private var err: [String] = []
        func append(_ stream: Stream, _ line: String) {
            lock.withLock { stream == .stdout ? out.append(line) : err.append(line) }
        }
        func text() -> (String, String) {
            lock.withLock { (out.joined(separator: "\n"), err.joined(separator: "\n")) }
        }
    }
}

/// Reads `fd` to EOF, calling `body` per line. `\r` also ends a line, so
/// progress bars that redraw in place become separate lines (empty ones dropped).
private func readLines(fd: Int32, _ body: (String) -> Void) {
    var pending = [UInt8]()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    func emit(_ bytes: ArraySlice<UInt8>) {
        body(String(decoding: bytes, as: UTF8.self))
    }
    while true {
        let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n < 0 { if errno == EINTR { continue } else { break } }
        if n == 0 { break }
        pending.append(contentsOf: buffer[0..<n])
        var start = 0
        for i in 0..<pending.count where pending[i] == 0x0A || pending[i] == 0x0D {
            // Keep deliberate blank lines (`\n\n`) but not the empty half of `\r\n`.
            let blankAfterCR = pending[i] == 0x0A && i > 0 && pending[i - 1] == 0x0D
            if i > start || (pending[i] == 0x0A && !blankAfterCR) { emit(pending[start..<i]) }
            start = i + 1
        }
        pending.removeFirst(start)
    }
    if !pending.isEmpty { emit(pending[...]) }
}

private func withCStringArray<R>(_ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> R) -> R {
    let pointers = strings.map { strdup($0) } + [nil]
    defer { pointers.forEach { free($0) } }
    return body(pointers)
}

enum Shell {
    static let preludeKey = "shellPrelude"

    /// Runs before every script. `zsh -l` reads ~/.zprofile but not ~/.zshrc,
    /// where version managers like fnm are usually set up; the default loads
    /// fnm if it's installed and is a no-op otherwise.
    static let defaultPrelude = #"command -v fnm >/dev/null 2>&1 && eval "$(fnm env --shell zsh)""#

    static var prelude: String {
        UserDefaults.standard.string(forKey: preludeKey) ?? defaultPrelude
    }

    /// Single-quote for zsh unless the string is plainly safe.
    static func quote(_ s: String) -> String {
        if !s.isEmpty, s.allSatisfy({ $0.isLetter || $0.isNumber || "_./=:,+-@%".contains($0) }), s.allSatisfy(\.isASCII) {
            return s
        }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func command(_ script: String, _ args: [String]) -> String {
        ([script] + args).map(quote).joined(separator: " ")
    }
}
