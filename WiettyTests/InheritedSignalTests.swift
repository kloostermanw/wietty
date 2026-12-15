import Darwin
import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// A child the core starts gets every signal at its default action and none blocked.
///
/// An ignored disposition and a blocked mask both survive fork and exec, so a child
/// would otherwise inherit whatever its server was left with: the `xcodebuild` test host
/// blocks SIGHUP, SIGINT and SIGQUIT, and a process that ignores SIGINT and SIGTERM
/// cannot be stopped short of SIGKILL. Each test ignores and blocks SIGUSR1 in this
/// process (both restored after), starts a child through one of the core's spawn sites
/// and has a probe in it report SIGUSR1's disposition and whether it is blocked.
///
/// The probe is Perl, because `ps` on macOS shows the blocked set but not the ignored
/// one. It runs in the child's shell, so what it reports is what that shell passed on.
/// A managed process runs its command in a zsh subshell (`( ... )`), which resets an
/// ignored disposition by itself, so there the probe sees the mask only; the outer
/// `zsh -l -c`, which a stop's `killpg` reaches too, keeps what it inherited.
/// `ServerProcessTests.aStoppedProcessEndsWithoutWaitingOutItsGrace` covers that half
/// with the real server. `/bin/sh -c` keeps both, so the `Process` test sees both.
@Suite(.serialized) struct InheritedSignalTests {
    /// Prints `SIG-STATE <disposition> <blocked|open>` for SIGUSR1.
    private static let probe = #"""
        /usr/bin/perl -MPOSIX -e '$s = POSIX::SigSet->new; sigprocmask(SIG_BLOCK, undef, $s); print "SIG-STATE ", ($SIG{USR1} // "DEFAULT"), " ", ($s->ismember(SIGUSR1) ? "blocked" : "open"), "\n"'
        """#

    /// What a child that inherited nothing reports.
    private static let clean = "SIG-STATE DEFAULT open"

    private static func state(in output: String) -> String? {
        output.split(whereSeparator: \.isNewline)
            .first { $0.hasPrefix("SIG-STATE") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Ignores and blocks SIGUSR1 on this thread while `body` runs, and restores both.
    /// The spawn has to happen inside: a child inherits the mask of the thread that
    /// spawned it.
    private static func withSIGUSR1IgnoredAndBlocked<T>(_ body: () throws -> T) rethrows -> T {
        let previous = signal(SIGUSR1, SIG_IGN)
        var blocked = sigset_t()
        sigemptyset(&blocked)
        sigaddset(&blocked, SIGUSR1)
        var old = sigset_t()
        pthread_sigmask(SIG_BLOCK, &blocked, &old)
        defer {
            pthread_sigmask(SIG_SETMASK, &old, nil)
            signal(SIGUSR1, previous)
        }
        return try body()
    }

    private final class TextSink: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = ""
        var text: String { lock.lock(); defer { lock.unlock() }; return storage }
        func append(_ bytes: [UInt8]) -> Bool {
            lock.lock(); defer { lock.unlock() }
            storage += String(decoding: bytes, as: UTF8.self)
            guard let report = storage.range(of: "SIG-STATE") else { return false }
            // A terminal ends the line with CR LF, one `Character`, so bytes are searched.
            return storage[report.upperBound...].utf8.contains(UInt8(ascii: "\n"))
        }
    }

    /// Managed processes, tests and checks (`posix_spawn`).
    @MainActor
    @Test func aManagedProcessStartsWithDefaultSignals() async throws {
        var output = ""
        var exit: Int32?
        _ = try Self.withSIGUSR1IgnoredAndBlocked {
            try PTYProcessLauncher(spawnsFromTestHost: true).launch(
                command: Self.probe, directory: URL(fileURLWithPath: "/tmp"), environment: [:],
                onOutput: { output += $0 },
                onExit: { exit = $0 }
            )
        }
        let start = ContinuousClock.now
        while exit == nil {
            try #require(ContinuousClock.now - start < .seconds(5), "no report: \(output)")
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(exit == 0)
        #expect(Self.state(in: output) == Self.clean, "output: \(output)")
    }

    /// Every terminal's shell (`forkpty`, reset between fork and exec).
    @Test func aTerminalsShellStartsWithDefaultSignals() throws {
        let pty = try Self.withSIGUSR1IgnoredAndBlocked {
            try RawPTY.spawn(command: Self.probe, directory: URL(fileURLWithPath: "/tmp"),
                             environment: [:], size: TerminalSize(cols: 200, rows: 24),
                             shell: "/bin/zsh")
        }
        defer { pty.terminate() }
        let sink = TextSink()
        let found = DispatchSemaphore(value: 0)
        pty.startReading(onBytes: { bytes in
            if sink.append(bytes) { found.signal() }
        }, onExit: { _ in })
        try #require(found.wait(timeout: .now() + 5) == .success, "no report: \(sink.text)")
        #expect(Self.state(in: sink.text) == Self.clean, "output: \(sink.text)")
    }

    /// The git and freshness probes, through Foundation's `Process`.
    @Test func aCommandRunByProcessStartsWithDefaultSignals() throws {
        let result = Self.withSIGUSR1IgnoredAndBlocked {
            ProcessCommandRunner().run("/bin/sh", ["-c", Self.probe], workingDirectory: nil)
        }
        try #require(result.status == 0, "probe failed: \(result.stderr)")
        #expect(Self.state(in: result.stdout) == Self.clean, "output: \(result.stdout)")
    }
}
