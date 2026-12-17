import SwiftUI
import WiettyShared

struct ChecksLineView: View {
    let checks: GitChecks

    /// What the line's colour says.
    enum Status: Equatable {
        case failed
        case running
        case passed
    }

    var body: some View {
        Text(checks.summary)
            .font(.caption)
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    /// Failures win over pending, which wins over success. A cancelled check counts
    /// as a failure. The serving side colours its own line by the same rule.
    static func status(of checks: GitChecks) -> Status {
        if checks.failing + checks.cancelled > 0 { return .failed }
        if checks.pending > 0 { return .running }
        return .passed
    }

    private var color: Color {
        switch Self.status(of: checks) {
        case .failed: return .red
        case .running: return .yellow
        case .passed: return .green
        }
    }
}
