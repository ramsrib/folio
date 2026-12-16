import Foundation

/// Wait for something a debounce or the watcher will do, instead of sleeping a
/// fixed time: CI runners are slower and busier than a laptop, so a fixed sleep
/// that always passes locally fails there. Returns whether it happened.
@MainActor
@discardableResult
func eventually(within timeout: Duration = .seconds(10), _ condition: () throws -> Bool) async rethrows -> Bool {
    let deadline = ContinuousClock.now + timeout
    while try !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return true
}
