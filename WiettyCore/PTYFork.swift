import Darwin
import Foundation

/// Starts a shell on a pseudo terminal of its own with `forkpty`: the child leads a
/// session and a process group, with the pty as its controlling terminal. So a signal
/// to the group reaches the whole tree, and when the process holding the master goes,
/// however it goes, the kernel hangs the session up.
///
/// The hangup depends on the server being the master's only holder, which holds
/// because every child the core starts closes every descriptor from 3 up.
///
/// The session and the group are in place when `spawn` returns: `forkpty` makes them
/// in the child, a moment after the fork, and `spawn` waits for that, 100 ms at most.
///
/// What the hangup takes with a killed server is the session's leader and its
/// foreground group. A program that ignores SIGHUP survives it, and so does a job the
/// shell put in the background or started with `nohup`.
///
/// One place for a terminal's shell (`RawPTY`) and a managed process's
/// (`PTYProcessLauncher`), because what happens between the fork and the exec has to
/// be the same for both and is easy to get wrong.
package enum PTYFork {
    /// How long `spawn` waits at most for the child's `setsid`, by the clock, and how
    /// long it sleeps between two looks. The group must exist when a launch returns,
    /// because a caller may signal it at once and reads ESRCH as gone. A child that has
    /// not led its session by then is left to its own pace. The bound is a deadline
    /// rather than a count of sleeps, since `usleep` oversleeps.
    private static let sessionWaitBound: UInt64 = 100_000_000 // nanoseconds
    private static let sessionWaitStep: useconds_t = 100 // microseconds

    /// - Parameters:
    ///   - shell: the executable, also `argv[0]`.
    ///   - arguments: the whole argument vector, `shell` first.
    ///   - environment: the child's whole environment.
    ///   - directory: where the child starts, or nil for the parent's.
    ///   - window: the pty's size at its creation, or nil for none.
    /// - Returns: the master's descriptor and the child's pid, or nil when the pty
    ///   could not be allocated or the fork failed.
    package static func spawn(shell: String, arguments: [String], environment: [String: String],
                              directory: String?, window: winsize?) -> (master: Int32, pid: pid_t)? {
        // Everything the child needs is built BEFORE the fork. Between fork and
        // exec only async-signal-safe calls are legal: the child inherits one
        // thread but every lock the parent held, so allocating, retaining, or
        // otherwise touching the Swift runtime there can deadlock outright. That
        // is why the argv and environment are C arrays already, and why the child
        // block below calls nothing but `signal`, `sigprocmask`, `close`, `chdir`,
        // `execve` and `_exit`, every one of which is async-signal-safe.
        let cArgv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        let cEnv: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        let cShell = strdup(shell)
        let cDirectory = directory.flatMap { strdup($0) }
        defer {
            cArgv.forEach { free($0) }
            cEnv.forEach { free($0) }
            free(cShell)
            free(cDirectory)
        }

        // The highest descriptor the child might have inherited, read before the
        // fork for the same reason the strings are built here. Darwin's
        // `getdtablesize` is the soft `RLIMIT_NOFILE` clamped to
        // `kern.maxfilesperproc`, and no descriptor can be numbered at or above
        // it. Closing every one up to it costs about 10 ms at the 61440 a
        // developer's machine allows, and about 1.2 ms at the 8192 the app raises
        // its limit to at launch (`DescriptorLimit`), which is why it is not capped
        // lower: a cap would leak whatever is numbered above it.
        let descriptorLimit = getdtablesize()

        var master: Int32 = -1
        var size = window ?? winsize()
        let pid = window == nil ? forkpty(&master, nil, nil, nil) : forkpty(&master, nil, nil, &size)
        guard pid >= 0 else { return nil }
        if pid == 0 {
            // Child. `forkpty` has already made this a session leader with the pty
            // as its controlling terminal, which also makes it a process group
            // leader, so `terminate` can signal the group and reach the whole tree.
            //
            // Inherited signal state is reset before the exec, and it has to be. An
            // ignored disposition and a blocked signal mask both survive fork *and*
            // exec, so without this the shell inherits whatever the process that
            // launched Wietty happened to leave behind. That is measured rather
            // than theoretical: the `xcodebuild test` host blocks SIGHUP, SIGINT and
            // SIGQUIT, and a shell that inherits that mask can be neither
            // interrupted nor hung up, so `^C` reaches nothing and `terminate`
            // leaves the whole tree running. `signal` and `sigprocmask` are both
            // async-signal-safe, which is what makes them legal between fork and
            // exec; the loop is plain arithmetic for the same reason.
            var number: Int32 = 1
            while number < NSIG {
                signal(number, SIG_DFL)
                number += 1
            }
            var unblocked = sigset_t()
            sigemptyset(&unblocked)
            sigprocmask(SIG_SETMASK, &unblocked, nil)
            // The child keeps the pty on 0, 1 and 2 and nothing else. Almost no
            // descriptor in this app is `FD_CLOEXEC`, so without this the shell
            // and everything it starts would hold the app's listening sockets,
            // its viewers' connections and its open files (issue 85). The ones
            // that are marked still leave a window, since Darwin has no
            // `SOCK_CLOEXEC` and a fork on another thread can land between the
            // `socket` and the `fcntl`. `close` is async-signal-safe, and closing
            // a number that is not open is a harmless `EBADF`.
            var descriptor: Int32 = 3
            while descriptor < descriptorLimit {
                close(descriptor)
                descriptor += 1
            }
            if let cDirectory { _ = chdir(cDirectory) }
            execve(cShell, cArgv, cEnv)
            // Only reachable if execve failed. 127 is what a shell reports for a
            // command it could not run.
            _exit(127)
        }
        let deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + sessionWaitBound
        while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline {
            let session = getsid(pid)
            if session == pid || session == -1 { break }
            usleep(sessionWaitStep)
        }
        return (master, pid)
    }
}
