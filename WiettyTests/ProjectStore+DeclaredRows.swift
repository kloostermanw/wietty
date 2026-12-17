import Foundation
import WiettyCore
@testable import Wietty

extension ProjectStore {
    /// Turns config sync on for a workspace of a test that has no `wietty.json`, so its
    /// config can be edited. The file lands in the workspace's own scratch folder.
    func syncForTest(_ workspace: UUID) {
        guard let project = projects.first(where: { $0.id == workspace }), !isSyncEnabled(project) else { return }
        try? enableConfigSync(for: workspace)
    }

    /// A declared terminal row with no session. True when it was added.
    @discardableResult func declareTerminalRow(slot: String, for workspace: UUID) -> Bool {
        syncForTest(workspace)
        return (try? addTerminalRow(slot: slot, for: workspace)) != nil
    }
}
