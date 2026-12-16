// A test that hangs inside code that never checks for cancellation (a regex
// match, a blocking read) can't be stopped by Swift Testing's .timeLimit: that
// only marks the test failed and asks it to stop. And killing `swift test`
// leaves its test process (swiftpm-testing-helper) running, adopted by launchd.
// On 2026-12-15 two such processes pinned a core each for 19 hours.
//
// So the test process watches itself. When the bundle loads, a thread starts
// that ends the process when:
//   - its launcher is gone (the parent is now launchd, pid 1), or
//   - the run has gone on longer than FOLIO_TEST_TIMEOUT seconds (default 600;
//     0 turns this check off). Skipped while a debugger is attached.

#include "TestWatchdog.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

static double limit_seconds = 600;

double folio_test_watchdog_limit(void) { return limit_seconds; }

static int debugger_attached(void) {
    struct kinfo_proc info = {0};
    size_t size = sizeof info;
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) return 0;
    return (info.kp_proc.p_flag & P_TRACED) != 0;
}

// Time awake: a run that spans a closed lid isn't stuck.
static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_UPTIME_RAW, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static void *watch(void *start_ptr) {
    double start = *(double *)start_ptr;
    free(start_ptr);
    for (;;) {
        sleep(2);
        if (getppid() == 1) {
            fprintf(stderr, "\nFolioTests watchdog: the process that started these tests is gone; "
                            "exiting instead of running on unattended.\n");
            _exit(125);
        }
        if (limit_seconds > 0 && now() - start > limit_seconds && !debugger_attached()) {
            fprintf(stderr, "\nFolioTests watchdog: the test run passed %.0f s, so a test is probably "
                            "stuck in code that can't be cancelled; exiting. Set FOLIO_TEST_TIMEOUT "
                            "(seconds, 0 = no limit) to change this.\n", limit_seconds);
            _exit(124);
        }
    }
    return NULL;
}

__attribute__((constructor)) static void start_watchdog(void) {
    const char *env = getenv("FOLIO_TEST_TIMEOUT");
    if (env && *env) {
        char *end;
        double value = strtod(env, &end);
        if (*end == '\0' && value >= 0) limit_seconds = value;
        else fprintf(stderr, "FolioTests watchdog: ignoring FOLIO_TEST_TIMEOUT=%s (want seconds)\n", env);
    }
    double *start = malloc(sizeof *start);
    if (!start) return;
    *start = now();
    pthread_t thread;
    if (pthread_create(&thread, NULL, watch, start) == 0) pthread_detach(thread);
    else free(start);
}
