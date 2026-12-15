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

    /// What the child starts with: every signal at its default action though this
    /// process ignores SIGINT and SIGPIPE, none blocked though this thread blocks
    /// SIGUSR2, `/` as its working directory, `/dev/null` on its standard output, no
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
            print $out "INT=" . ($SIG{INT} // "") . "\\n";
            print $out "PIPE=" . ($SIG{PIPE} // "") . "\\n";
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
        // Ignore and block for the spawn only, and put back what was there.
        var oldInt = sigaction(), oldPipe = sigaction(), ignore = sigaction()
        ignore.__sigaction_u.__sa_handler = SIG_IGN
        sigaction(SIGINT, &ignore, &oldInt)
        sigaction(SIGPIPE, &ignore, &oldPipe)
        var block = sigset_t(), oldMask = sigset_t()
        sigemptyset(&block)
        sigaddset(&block, SIGUSR2)
        pthread_sigmask(SIG_BLOCK, &block, &oldMask)
        let spawned = Result { try launcher.spawn(exited: { status = $0 }) }
        pthread_sigmask(SIG_SETMASK, &oldMask, nil)
        sigaction(SIGINT, &oldInt, nil)
        sigaction(SIGPIPE, &oldPipe, nil)
        _ = try spawned.get()

        await controlUntil("perl's exit") { status != nil }
        #expect(status == 0)
        let lines = try String(contentsOfFile: report, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines == ["INT=", "PIPE=", "BLOCKED=0", "CWD=/", "STDOUT=null", "HELD=closed", "MARK=here"])
    }
}
