import Foundation
import Darwin

/// Launches shell commands under a pseudo-terminal via `forkpty` through `PTYFork`,
/// the child leading a session and a process group of its own with the pty as its
/// controlling terminal, so signals reach the whole tree and the child dies with
/// the process that holds the master. Output from
/// the pty master is streamed to `onOutput`; termination is reaped on a
/// background thread and reported via `onExit`. Callbacks are hopped to the main
/// actor, and every chunk the child wrote before it exited is delivered before
/// `onExit` (the pty's buffer holds far less than the drain's bound, so only a
/// writer that outlives the child and keeps the terminal full is cut off there, and
/// its later output still streams).
package struct PTYProcessLauncher: ProcessLaunching {
    /// Opt out of the test-host refusal below. Only this type's own suite should set
    /// it, and only with commands it wrote itself: it is the one place that has to
    /// reach a real shell to have anything to assert on.
    private let spawnsFromTestHost: Bool

    package init(spawnsFromTestHost: Bool = false) {
        self.spawnsFromTestHost = spawnsFromTestHost
    }

    /// Login shell used to run commands, so PATH and shell setup match a terminal.
    private var shell: String { ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh" }

    /// True when this process is a test host rather than the app.
    ///
    /// `ProjectStore` defaults both of its supervisors to a real launcher, so a test
    /// that builds a store without injecting a fake gets this type, and applying a
    /// definition with `auto_start` launches for real, in a login shell, with the
    /// developer's own `HOME`. A fixture command written to look dangerous then is
    /// dangerous. This is the backstop that keeps the default from being a live one:
    /// tests that genuinely exercise launching inject `FakeProcessLauncher`.
    ///
    /// The signals are read together because the suite is Swift Testing rather than
    /// XCTest: `XCTestConfigurationFilePath` is set by `xcodebuild test`, and the
    /// loaded-class check still holds when a bundle is run some other way.
    package static var isRunningInTestHost: Bool { TestHost.isActive }

    package func launch(
        command: String,
        directory: URL,
        environment: [String: String],
        onOutput: @escaping @MainActor (String) -> Void,
        onExit: @escaping @MainActor (Int32) -> Void
    ) throws -> ProcessHandle {
        // 0. Never reach a real shell from a test host unless asked to explicitly.
        guard spawnsFromTestHost || !Self.isRunningInTestHost else {
            throw ProcessLaunchError.spawnRefusedInTestHost
        }

        // A missing or unexecutable shell is refused here: after the fork the child
        // would only exit 127, which a supervisor's `auto_restart` could launch again.
        guard access(shell, X_OK) == 0 else { throw ProcessLaunchError.spawnFailed(errno) }

        // 1. The command line: `<shell> -l -c "cd <dir> && (command<newline>)"`. The
        // closing parenthesis goes on a line of its own, so a command whose last
        // line ends in a `#` comment (or in a here document) does not swallow it.
        let fullCommand = "cd \(shellQuote(directory.path)) && (\(command)\n)"

        // 2. Environment: inherit + overrides + TERM.
        var mergedEnv = ProcessInfo.processInfo.environment
        for (k, v) in environment { mergedEnv[k] = v }
        if mergedEnv["TERM"] == nil { mergedEnv["TERM"] = "xterm-256color" }

        // 3. Fork on a pty of its own (`PTYFork`): the shell leads a session and a
        // process group with the pty as its controlling terminal, gets every signal at
        // its default action and none blocked, and none of the server's descriptors
        // (issue 85). The controlling terminal is what ends the process with a server
        // that is killed: the master closes with the server, and the kernel hangs the
        // session up. `posix_spawn` cannot give a child a controlling terminal
        // (measured: with `POSIX_SPAWN_SETSID`, zsh has none and survives).
        guard let child = PTYFork.spawn(shell: shell, arguments: [shell, "-l", "-c", fullCommand],
                                        environment: mergedEnv, directory: nil, window: nil) else {
            throw ProcessLaunchError.ptyAllocationFailed
        }
        let master = child.master
        let pid = child.pid

        // 6. Stream the master fd. The reads and the exit go through one serial
        // queue, and each hops to the main actor from it, so the main actor sees
        // them in the order they were queued: every chunk read before the exit is
        // delivered before it. The master is non-blocking so the drain at the exit
        // below can take what is there without waiting for more.
        let queue = DispatchQueue(label: "PTYProcessLauncher.output", qos: .utility)
        let flags = fcntl(master, F_GETFL)
        _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        let pty = PTYMaster(fd: master)
        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        source.setEventHandler {
            switch pty.read() {
            case .data(let text, _):
                DispatchQueue.main.async { MainActor.assumeIsolated { onOutput(text) } }
            case .wouldBlock:
                break
            case .end:
                source.cancel()
            }
        }
        source.setCancelHandler { pty.close() }
        source.resume()

        // 7. Reap the child on a background thread and report exit, after the
        // output. Once the child is gone, what it wrote is in the pty; the drain
        // reads it until a read would block, rather than to end of file, because a
        // grandchild that inherited the terminal (a daemon's start command that
        // forks) can keep it open for as long as it lives, and the exit must not
        // wait for that. Anything it writes later still streams through the source.
        // For the same reason the drain stops after `PTYExitDrain.exitDrainLimit`
        // bytes: a writer that keeps the terminal full would otherwise give it
        // something to read on every read, and the exit would never be reported.
        Thread.detachNewThread {
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
            queue.async {
                let end = PTYExitDrain.drain(read: pty.read) { text in
                    DispatchQueue.main.async { MainActor.assumeIsolated { onOutput(text) } }
                }
                if end == .end { source.cancel() }
                DispatchQueue.main.async { MainActor.assumeIsolated { onExit(code) } }
            }
        }

        return PTYHandle(pid: pid)
    }

    private func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// The master side of one launch's pty. Touched only on that launch's serial
/// output queue, so the descriptor is never read after it is closed, nor closed
/// twice.
private final class PTYMaster: @unchecked Sendable {
    typealias Read = PTYExitDrain.Read

    private var fd: Int32

    init(fd: Int32) { self.fd = fd }

    /// One non-blocking read, retried when a signal interrupts it, so a drain stops
    /// only when the pty really holds nothing more. A closed master reads as the end.
    func read() -> Read {
        guard fd >= 0 else { return .end }
        var buffer = [UInt8](repeating: 0, count: 4096)
        var n: Int
        repeat { n = Darwin.read(fd, &buffer, buffer.count) } while n < 0 && errno == EINTR
        if n > 0 { return .data(String(decoding: buffer[0..<n], as: UTF8.self), bytes: n) }
        if n < 0, errno == EAGAIN { return .wouldBlock }
        return .end // 0, or EIO once every slave descriptor is closed
    }

    func close() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }
}

/// The read of what a child left in its pty when it exited, kept apart from the
/// launcher so its bound can be tested without a writer that has to win a race.
package enum PTYExitDrain {
    /// One non-blocking read of the master: the text and how many bytes it took.
    package enum Read: Equatable { case data(String, bytes: Int), wouldBlock, end }
    /// Why the drain stopped: the pty held nothing more, every slave was closed, or
    /// the limit was reached with output still coming.
    package enum End: Equatable { case empty, end, limit }

    /// How much the drain at an exit reads at most, in bytes. What a child wrote just
    /// before it exited is in the pty's buffer, a few kilobytes, so the bound is far
    /// above it and only stops a writer that keeps the terminal full.
    package static let exitDrainLimit = 1024 * 1024

    /// Reads and delivers until a read would block, the end, or `limit` bytes read.
    package static func drain(limit: Int = exitDrainLimit, read: () -> Read,
                              deliver: (String) -> Void) -> End {
        var taken = 0
        while taken < limit {
            switch read() {
            case let .data(text, bytes):
                deliver(text)
                taken += bytes
            case .wouldBlock:
                return .empty
            case .end:
                return .end
            }
        }
        return .limit
    }
}

package enum ProcessLaunchError: Error, Equatable {
    case ptyAllocationFailed
    case spawnFailed(Int32)
    /// A real spawn was attempted from a test host. See `PTYProcessLauncher.isRunningInTestHost`.
    case spawnRefusedInTestHost
}

/// Signals the child's process group so the whole subtree is targeted.
package final class PTYHandle: ProcessHandle, @unchecked Sendable {
    private let pid: pid_t
    package init(pid: pid_t) { self.pid = pid }
    package func send(signal: Int32) { killpg(pid, signal) }
    /// The child leads its own session, and so its own group (`PTYFork`).
    package var processGroup: pid_t? { pid }
}
