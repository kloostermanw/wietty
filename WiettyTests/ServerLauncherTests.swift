import Darwin
import Foundation
import Testing
@testable import Wietty

/// The launcher with small programs in place of the server: what it refuses, that it
/// reaps a child and reports its status, and what the child is started with. The real
/// `wietty-server` launched through it is `ServerProcessTests`'.
@MainActor
@Suite struct ServerLauncherTests {
    @Test func aMissingExecutableThrows() {
        #expect(throws: ServerLaunchError.missingExecutable) {
            try ServerLauncher(executable: nil).launch(exited: { _ in })
        }
        let nowhere = URL(fileURLWithPath: NSTemporaryDirectory() + "no-such-server-\(UUID().uuidString)")
        #expect(throws: ServerLaunchError.missingExecutable) {
            try ServerLauncher(executable: nowhere).launch(exited: { _ in })
        }
    }

    /// The child's status reaches `exited` on the main actor, and it was reaped: no
    /// zombie is left, so the pid is gone.
    @Test func aChildIsReapedAndItsStatusReported() async throws {
        let launcher = ServerLauncher(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "exit 7"])
        var status: Int32?
        let pid = try launcher.spawn(exited: { status = $0 })
        let deadline = ContinuousClock.now + .seconds(5)
        while status == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(status == 7)
        errno = 0
        #expect(kill(pid, 0) == -1)
        #expect(errno == ESRCH)
    }

    /// What the child starts with: SIGUSR2 at its default action and not blocked though
    /// this process ignores it and this thread blocks it at the spawn (and so every
    /// signal, since the launcher resets them all alike), no signal blocked at all, `/`
    /// as its working directory, `/dev/null` on its standard output, no
    /// descriptor of this process, and the environment it was handed. Perl reads them,
    /// since a shell does not report a signal ignored on its entry.
    @Test func theChildStartsClean() async throws {
        let directory = TestScratch.root.appendingPathComponent("launch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let report = directory.appendingPathComponent("report").path
        // A descriptor this process holds without close on exec, which the child must
        // not have.
        let held = open(directory.appendingPathComponent("held").path, O_CREAT | O_RDWR, 0o600)
        try #require(held >= 0)
        defer { close(held) }

        let script = """
            use Cwd;
            open(my $out, ">", $ARGV[0]) or die;
            my $blocked = `/bin/ps -o blocked= -p $$`; $blocked =~ s/\\s//g;
            my @null = stat("/dev/null"); my @stdout = stat(STDOUT);
            my $held = open(my $h, "<&=", $ARGV[1]) ? "open" : "closed";
            print $out "USR2=" . ($SIG{USR2} // "DEFAULT") . "\\n";
            print $out "BLOCKED=$blocked\\n";
            print $out "CWD=" . getcwd() . "\\n";
            print $out "STDOUT=" . ($stdout[6] == $null[6] ? "null" : "other") . "\\n";
            print $out "HELD=$held\\n";
            print $out "MARK=" . ($ENV{WIETTY_LAUNCH_MARK} // "") . "\\n";
            """
        let launcher = ServerLauncher(executable: URL(fileURLWithPath: "/usr/bin/perl"),
                                      arguments: ["-e", script, report, String(held)],
                                      environment: ["PATH": "/usr/bin:/bin", "WIETTY_LAUNCH_MARK": "here"])
        var status: Int32?
        try Self.withSIGUSR2IgnoredAndBlocked {
            _ = try launcher.spawn(exited: { status = $0 })
        }

        await controlUntil("perl's exit") { status != nil }
        #expect(status == 0)
        let lines = try String(contentsOfFile: report, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines == ["USR2=DEFAULT", "BLOCKED=0", "CWD=/", "STDOUT=null", "HELD=closed", "MARK=here"])
    }

    /// Ignores SIGUSR2 in this process and blocks it on this thread while `body` runs,
    /// and restores both. The mask is per thread, so blocking touches no other test.
    /// The disposition is process wide, which is why it is SIGUSR2 and only around the
    /// spawn: no code of this repository sends, handles or ignores SIGUSR2
    /// (`InheritedSignalTests` uses SIGUSR1), so a process another test spawns in that
    /// span of microseconds inherits an ignored signal that no test sends.
    private static func withSIGUSR2IgnoredAndBlocked(_ body: () throws -> Void) rethrows {
        let previous = signal(SIGUSR2, SIG_IGN)
        var blocked = sigset_t()
        sigemptyset(&blocked)
        sigaddset(&blocked, SIGUSR2)
        var old = sigset_t()
        pthread_sigmask(SIG_BLOCK, &blocked, &old)
        defer {
            pthread_sigmask(SIG_SETMASK, &old, nil)
            signal(SIGUSR2, previous)
        }
        try body()
    }
}
