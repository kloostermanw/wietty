import Foundation
import SwiftUI
import Testing
import WiettyShared
@testable import Wietty

/// The freshness detail popover renders the checks of the `jobs` part that ask for
/// action without a wiring crash, the same insurance `WorkspaceConfigEditorViewTests` gives the config rows.
@MainActor
@Suite struct FreshnessViewTests {
    private func render(_ view: some View) -> Bool {
        ImageRenderer(content: view.frame(width: 260, height: 200)).nsImage != nil
    }

    @Test func detailViewRendersActionableResults() {
        let checks = [
            JobRow(name: "composer", state: .finished, actionNeeded: true, message: "run composer install",
                   detail: "composer.lock changed"),
            JobRow(name: "clean", state: .finished, actionNeeded: false),
            // No message from the server: the check's name stands in.
            JobRow(name: "deps", state: .running, actionNeeded: true),
        ]
        #expect(render(FreshnessDetailView(checks: checks)))
    }

    @Test func detailViewRendersWithNoActionableResults() {
        #expect(render(FreshnessDetailView(checks: [])))
    }
}
