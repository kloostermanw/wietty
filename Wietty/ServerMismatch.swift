import Foundation
import WiettyCore
import WiettyShared

/// A server from another build of Wietty: what the window says of it, and when it asks.
///
/// The server's build identity arrives in the local store's `settings` part
/// (`server.build`), and the window knows its own (`BuildIdentity.current`). A server
/// that differs runs other code than this window was built with, most often an older
/// server still running after an update. The window then asks once whether to restart
/// it ("Restart Server") or leave it ("Keep"); a restart closes every terminal it has
/// and ends every managed process, test and check.
enum ServerMismatch {
    /// The button that stops the server and launches this app's own.
    static let restart = "Restart Server"
    /// The button that leaves the server running, remembered for its build until the
    /// app quits.
    static let keep = "Keep"

    /// The alert's sentence: what the server is, and, when it has any open terminal,
    /// how many a restart closes.
    static func sentence(terminals: Int) -> String {
        let first = "The server is from another build of Wietty."
        switch terminals {
        case ...0: return first
        case 1: return first + " Restarting it closes 1 terminal."
        default: return first + " Restarting it closes \(terminals) terminals."
        }
    }

    /// Whether the window asks about the server `server`, being of build `own`, with the
    /// builds the user chose to keep in `kept`.
    ///
    /// An identity that is not known is not compared. False when the server names no
    /// build (one before 2.8.0 says nothing), and false when either identity fails
    /// `BuildIdentity.isKnown`: a build that could not find its own images reports
    /// `unknown`, so two such builds would look equal however they differ, and a broken
    /// one would otherwise ask on every launch, with an alert that offers to close
    /// every terminal. Otherwise true for a build other than `own` that is not kept.
    static func asks(server: String?, own: String, kept: Set<String>) -> Bool {
        guard let server, BuildIdentity.isKnown(server), BuildIdentity.isKnown(own) else { return false }
        return server != own && !kept.contains(server)
    }

    /// What the window does with its question when the local store's server is known.
    enum Step: Equatable {
        /// Put this question up.
        case ask(WindowChoice)
        /// Take the question shown back: the server it asked about is no longer there.
        case takeBack
        /// Leave the alert as it is.
        case nothing
    }

    /// The window's decision for the server it is connected to.
    ///
    /// - Parameters:
    ///   - server: the build the connected server names, or nil while the store is not
    ///     connected (a question shown then stays: a drop says nothing of the server).
    ///   - own: this window's build.
    ///   - kept: the builds Keep was pressed for.
    ///   - shown: the question the window has up, or nil.
    ///   - terminals: the open terminals, for the sentence.
    ///
    /// A server that `asks` is asked about, unless a question about that build is up
    /// already. A server that does not ask (this window's build, a kept one, one not
    /// known) takes back a question still up.
    static func step(server: String?, own: String, kept: Set<String>, shown: WindowChoice?,
                     terminals: Int) -> Step {
        guard let server else { return .nothing }
        if asks(server: server, own: own, kept: kept) {
            if shown?.build == server { return .nothing }
            return .ask(.mismatch(build: server, terminals: terminals))
        }
        return shown == nil ? .nothing : .takeBack
    }

    /// How many terminals a restart closes: the rows, over all workspaces, that have a
    /// session that has not ended (`TerminalRow.ended`). A row with no session has
    /// nothing to close.
    static func openTerminals(in workspaces: [Workspace]) -> Int {
        workspaces.reduce(0) { count, workspace in
            count + workspace.terminals.filter { !$0.session.isEmpty && !$0.ended }.count
        }
    }
}
