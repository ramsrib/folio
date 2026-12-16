import Testing
import TestWatchdog

@Suite("Test watchdog")
struct WatchdogTests {
    // SwiftPM links TestWatchdog.o into the bundle directly; this checks it
    // stays that way, since a missing watchdog would fail silently.
    @Test("The watchdog is loaded with the test bundle")
    func loaded() {
        #expect(folio_test_watchdog_limit() >= 0)
    }
}
