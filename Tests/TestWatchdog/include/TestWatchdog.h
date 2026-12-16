#pragma once

/// Seconds the watchdog lets a test run go on, or 0 when only the orphan check
/// is on. Tests call it so the linker keeps the watchdog in the test bundle.
double folio_test_watchdog_limit(void);
