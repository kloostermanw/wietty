import SwiftUI
import WiettyShared

/// The popover shown when the card's `!` marker is clicked: the checks that are
/// asking for action (`JobWorkspace.checksNeedingAction`), each with its instruction
/// and, when the command printed something, that output as secondary detail. Drawn
/// as the rows carry them: a check's verdict arrives a turn after its run ends, so
/// nothing here is derived from a row's state. A clean check is not news.
struct FreshnessDetailView: View {
    let checks: [JobRow]

    static let title = "Needs attention"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(Self.title)
                .font(.headline)
            ForEach(checks.filter { $0.actionNeeded == true }) { check in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.red)
                            .font(.caption)
                        Text(check.message ?? check.name)
                    }
                    if let detail = check.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .padding(.leading, 18)
                    }
                }
            }
        }
        .padding(12)
        .frame(minWidth: 220, alignment: .leading)
    }
}
