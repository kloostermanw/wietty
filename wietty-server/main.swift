import Dispatch
import Foundation
import WiettyCore

// The server of one settings directory: takes its lock, builds the core, serves until
// it is told to stop. Everything it does is `CoreRuntime`'s.
//
// Which directory is `SettingsDirectory.url`: the one `WIETTY_CONFIG_DIR` names, else
// `~/.config/wietty`. It exits 0 when stopped (`server.stop`, SIGTERM or SIGINT), 75
// when another server holds the directory's lock and 1 when the core could not be
// made, with one line on standard error saying why (`ServerExit`).

signal(SIGPIPE, SIG_IGN)
signal(SIGHUP, SIG_IGN)

let runtime: CoreRuntime
do {
    runtime = try CoreRuntime()
} catch ServerLockError.held {
    exit(ServerExit.lockHeld)
} catch {
    // A `ServerLockError` (the only thing the init throws), which names no secret.
    FileHandle.standardError.write(Data("wietty-server: \(error)\n".utf8))
    exit(ServerExit.failed)
}

let stop: @MainActor () -> Void = {
    runtime.stop()
    exit(ServerExit.stopped)
}
runtime.onServerStop = stop

// A signal's default action is taken before a dispatch source sees it, so each is
// ignored first and then read from its source.
var signals: [any DispatchSourceSignal] = []
for number in [SIGTERM, SIGINT] {
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler { MainActor.assumeIsolated { stop() } }
    source.resume()
    signals.append(source)
}

Task { @MainActor in await runtime.start() }
// The main run loop serves the main queue (the main actor, the signal sources) and
// whatever is scheduled on the run loop itself, which `dispatchMain` alone would never
// run. It would return only with no source at all; the main queue is then still
// served, by `dispatchMain`, which never returns.
RunLoop.main.run()
dispatchMain()
