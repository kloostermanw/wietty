import Foundation
import Observation
import WiettyShared

/// Holds the feed of the log the pane shows, and only that one.
///
/// A feed is a subscription on the serving Mac, and a connection allows at most
/// `ControlProtocol.maxLogSubscriptions`, so the pane never keeps a feed it no longer
/// draws: every change of what it shows stops the old one before a new one starts.
@MainActor @Observable final class LogPaneModel {
    private(set) var feed: LogFeed?
    /// What `feed` was made for. The store is held weakly: the feed holds it already,
    /// and identity is all that is asked of it here.
    @ObservationIgnored private var ref: ProcessLogRef?
    @ObservationIgnored private weak var store: WorkspaceStore?

    /// Stops the feed it held and starts one for `ref` on `store`. Nil shows none.
    /// The same ref on the same store keeps the feed it has, unless that feed is dead
    /// (the job was gone, or the subscription refused, as the ninth one is): asked
    /// again for it, as Open log does (`PaneRouter.logOpens`), it tries a fresh feed.
    func show(_ ref: ProcessLogRef?, store: WorkspaceStore?) {
        if let feed, !feed.gone, feed.error == nil,
           let ref, let store, ref == self.ref, store === self.store { return }
        feed?.stop()
        feed = nil
        self.ref = nil
        self.store = nil
        guard let ref, let store else { return }
        let feed = store.log(of: ref.job)
        feed.start()
        self.feed = feed
        self.ref = ref
        self.store = store
    }
}
