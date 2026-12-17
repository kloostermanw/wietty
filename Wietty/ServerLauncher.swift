import Darwin
import Foundation

enum ServerLaunchError: Error, Equatable {
    /// `wietty-server` is not in the bundle, or is not executable.
    case missingExecutable
    /// `posix_spawn` failed, with its error number.
    case spawnFailed(Int32)
}

/// Starts this app's server. A protocol so a test replaces the process by a script.
@MainActor
protocol ServerLaunching {
    /// - Parameter exited: called on the main actor with the child's exit status once
    ///   it has ended and been reaped (-1 when it did not exit, for instance when a
    ///   signal killed it).
    func launch(exited: @escaping @MainActor (Int32) -> Void) throws
}

/// Launches `wietty-server` of this bundle as a process that outlives the app.
///
/// - A session of its own (`POSIX_SPAWN_SETSID`), so it is in neither the app's
///   process group nor its terminal session, and has no controlling terminal.
/// - No descriptor of the app (`POSIX_SPAWN_CLOEXEC_DEFAULT`), and `/dev/null` on its
///   standard streams.
/// - Every signal at its default action and none blocked (`POSIX_SPAWN_SETSIGDEF`,
///   `POSIX_SPAWN_SETSIGMASK`): an ignored signal and the mask are inherited across
///   `exec`, and the server's terminals start from what the server has.
/// - `/` as its working directory, not whatever the app's was.
/// - The app's environment unchanged, which is what every terminal of that server
///   starts from, and what makes window and server name the same settings directory
///   (`WIETTY_CONFIG_DIR`) and the same temporary directory (`TMPDIR`), and so the same
///   two sockets.
///
/// A child that ends while the app runs is reaped here, so it leaves no zombie, and its
/// status is handed to the launch's `exited`. The app never ends the server: quitting
/// leaves it running.
@MainActor
final class ServerLauncher: ServerLaunching {
    private let executable: URL?
    private let arguments: [String]
    private let environment: [String: String]?
    /// The exit sources of children still running, held so they are not cancelled.
    private var watches: [pid_t: any DispatchSourceProcess] = [:]

    /// - Parameters:
    ///   - executable: what to run; nil is `ServerLaunchError.missingExecutable`.
    ///   - arguments: its arguments after its own path.
    ///   - environment: nil for the app's own, which is the launch's. A test passes one
    ///     of its own, since the test host's would make the server a test host.
    init(executable: URL? = Bundle.main.url(forAuxiliaryExecutable: "wietty-server"),
         arguments: [String] = [], environment: [String: String]? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
    }

    func launch(exited: @escaping @MainActor (Int32) -> Void) throws {
        try spawn(exited: exited)
    }

    /// `launch`, returning the child's pid, which only a test needs.
    @discardableResult
    func spawn(exited: @escaping @MainActor (Int32) -> Void) throws -> pid_t {
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ServerLaunchError.missingExecutable
        }
        // Each step checked: a spawn that went ahead after a failed `addopen` would start
        // the server with a descriptor 0, 1 or 2 missing, which its first open would take.
        func check(_ code: Int32) throws {
            if code != 0 { throw ServerLaunchError.spawnFailed(code) }
        }
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            try check(posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", O_RDWR, 0))
        }
        try check(posix_spawn_file_actions_addchdir_np(&actions, "/"))

        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                                                              | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)))
        // Every signal that can be caught or ignored back to its default action. SIGKILL
        // and SIGSTOP can be neither, and are left out.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for number in 1..<NSIG where number != SIGKILL && number != SIGSTOP {
            sigaddset(&defaults, number)
        }
        try check(posix_spawnattr_setsigdefault(&attributes, &defaults))
        var mask = sigset_t()
        sigemptyset(&mask)
        try check(posix_spawnattr_setsigmask(&attributes, &mask))

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        let envp: [UnsafeMutablePointer<CChar>?]? = environment.map { variables in
            variables.map { strdup("\($0.key)=\($0.value)") } + [nil]
        }
        defer { envp?.forEach { free($0) } }
        var pid: pid_t = 0
        let result: Int32
        if let envp {
            result = posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp)
        } else {
            result = posix_spawn(&pid, executable.path, &actions, &attributes, argv, environ)
        }
        guard result == 0 else { throw ServerLaunchError.spawnFailed(result) }

        // A child that has already exited when the source is made is still reported:
        // libdispatch delivers the exit of a process it finds gone at registration.
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                let code = Self.reap(pid)
                self?.watches[pid]?.cancel()
                self?.watches[pid] = nil
                exited(code)
            }
        }
        watches[pid] = source
        source.resume()
        return pid
    }

    /// Waits for `pid`, which has exited, and answers its exit status, or -1 when it did
    /// not exit (a signal ended it) or was already reaped.
    private static func reap(_ pid: pid_t) -> Int32 {
        var status: Int32 = 0
        var result: pid_t
        repeat {
            result = waitpid(pid, &status, 0)
        } while result == -1 && errno == EINTR
        guard result == pid else { return -1 }
        // WIFEXITED and WEXITSTATUS, which Swift does not import as macros.
        return status & 0x7f == 0 ? (status >> 8) & 0xff : -1
    }
}
