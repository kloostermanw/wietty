import Darwin
import Foundation

/// The end of the managed processes, tests and checks when the server stops
/// (`CoreRuntime.stop`). Their groups were sent SIGTERM; this waits for them to be
/// gone, polling, and sends SIGKILL to the groups still there near the end of the
/// bound. It blocks its caller for at most the bound, because the stop is
/// synchronous and the process exits right after it.
///
/// A managed process is hung up by the kernel when a server that is killed goes,
/// since its pty is its controlling terminal (`PTYFork`). `stop()` still ends them
/// itself: a hangup is not acted on by a process that ignores it, and a clean stop
/// should not rely on one. Without this, a quiet one (an idle dev server, a watcher)
/// would outlive a server that stops cleanly and keep its port.
package enum ProcessShutdown {
    /// How long a group has, after SIGTERM, before it is sent SIGKILL.
    package static let terminationGrace: Duration = .milliseconds(800)
    /// How often the groups are looked at, in microseconds.
    package static let pollInterval: useconds_t = 10_000

    /// Waits for `groups` to be gone, SIGKILL after `grace`, and returns, at the
    /// latest at `bound`, the groups still there then (normally none).
    @discardableResult
    package static func waitForEnd(of groups: [pid_t], grace: Duration = terminationGrace,
                                   bound: Duration) -> [pid_t] {
        let clock = ContinuousClock()
        let start = clock.now
        var left = groups.filter(exists)
        var killed = false
        while !left.isEmpty {
            let elapsed = clock.now - start
            if !killed, elapsed >= grace {
                left.forEach { killpg($0, SIGKILL) }
                killed = true
            }
            if elapsed >= bound { break }
            usleep(pollInterval)
            left = left.filter(exists)
        }
        return left
    }

    /// Whether any process is left in the group. A group whose leader has exited but
    /// was not reaped yet still counts, for the moment its launcher's reaping thread
    /// takes.
    private static func exists(_ group: pid_t) -> Bool {
        killpg(group, 0) == 0 || errno != ESRCH
    }
}
