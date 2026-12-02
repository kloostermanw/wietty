import Foundation

/// How a moment that is waited for, such as the end of the pane's held back stopped
/// screen (`LocalTerminalView`), is scheduled and called off.
///
/// A value and not a call to `Task.sleep`, so a test holds the moment itself: it
/// keeps what is scheduled and fires it when it chooses, and nothing waits.
struct HoldTimer {
    /// Calls `fire` on the main actor once `delay` has passed, unless the closure
    /// this answers was called first.
    var schedule: @MainActor (_ delay: Duration, _ fire: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)

    /// The app's: a sleeping task, cancelled by the closure it answers.
    static let sleeping = HoldTimer { delay, fire in
        let task = Task { @MainActor in
            guard (try? await Task.sleep(for: delay)) != nil else { return }
            fire()
        }
        return { task.cancel() }
    }
}
