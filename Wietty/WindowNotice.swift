import Foundation
import Observation

/// The window's own sentence for its alert: libghostty's setup error, and "Select a
/// terminal first, then pick a prompt template.". The frontend's, held here and sent
/// nowhere. The server's failures reach the alert as the local store's notices
/// (`ActionAlert.shown`).
@MainActor
@Observable
final class WindowNotice {
    var sentence: String?
}
