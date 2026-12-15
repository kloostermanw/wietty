import Dispatch
import Foundation
import os
import WiettyCore

// The server of one settings directory: takes its lock, builds the core, serves until
// it is told to stop. Everything it does is `CoreRuntime`'s.
//
// Which directory is `SettingsDirectory.url`: the one `WIETTY_CONFIG_DIR` names, else
// `~/.config/wietty`. It exits 0 when stopped (`server.stop`, SIGTERM or SIGINT), 75
// when another server holds the directory's lock, and 1 when the core could not be
// made or its control socket could not be bound (`ServerExit`). A failure is logged
// with its reason, to the unified log as the core logs and as one line on standard
// error for a run from a terminal (the app launches it with both streams on
// /dev/null).

let log = Logger(subsystem: "eu.kloosterman.wietty", category: "server")

/// Says why the server cannot serve, in both places. `reason` names a path or an
/// errno, never a secret.
func fail(_ reason: String) -> Never {
    log.error("could not start: \(reason, privacy: .public)")
    FileHandle.standardError.write(Data("wietty-server: \(reason)\n".utf8))
    exit(ServerExit.failed)
}

// Every signal the server handles is caught by a handler that does nothing, never
// ignored: an ignored disposition is inherited across exec by every child (a managed
// process, a check, git), while a caught one is reset to the default there. A caught
// signal is still seen by a dispatch source, and a caught SIGPIPE still turns a write
// into `EPIPE`. SIGHUP and SIGPIPE have no action beyond that.
for number in [SIGPIPE, SIGHUP, SIGTERM, SIGINT] {
    signal(number) { _ in }
}

let runtime: CoreRuntime
do {
    runtime = try CoreRuntime()
} catch ServerLockError.held {
    exit(ServerExit.lockHeld)
} catch {
    // A `ServerLockError` (the only thing the init throws).
    fail("\(error)")
}

/// Stops the core and exits 0, for `server.stop` and for a signal.
func stop(by cause: String) {
    MainActor.assumeIsolated {
        log.notice("stopping (\(cause, privacy: .public))")
        runtime.stop()
    }
    exit(ServerExit.stopped)
}
runtime.onServerStop = { stop(by: "server.stop") }

var signals: [any DispatchSourceSignal] = []
for (number, name) in [(SIGTERM, "SIGTERM"), (SIGINT, "SIGINT")] {
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { stop(by: name) }
    source.resume()
    signals.append(source)
}

Task { @MainActor in
    // The settings directory's path is no secret; the core logs folder paths publicly.
    log.notice("serving \(SettingsDirectory.url.path, privacy: .public)")
    await runtime.start()
    // Nobody can reach a server whose control socket does not listen, and it would hold
    // the lock, so every later launch on the directory would exit 75 and find nothing.
    guard runtime.controlIsUp else {
        runtime.stop()
        let path = runtime.endpoints.control
        fail(path.isEmpty ? "the control socket has no path that fits a socket address"
                          : "the control socket could not be bound at \(path)")
    }
}
// The main run loop serves the main queue (the main actor, the signal sources) and
// whatever is scheduled on the run loop itself, which `dispatchMain` alone would never
// run. It would return only with no source at all; the main queue is then still
// served, by `dispatchMain`, which never returns.
RunLoop.main.run()
dispatchMain()
