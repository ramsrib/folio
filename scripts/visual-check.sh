#!/usr/bin/env bash
# Generate visual PNG snapshots of Folio's real WKWebView reader (across themes,
# open drawers, selection, and inline diff) and, when a GUI session is active,
# capture the full macOS app window as well. Output lands in build/visual/.
set -euo pipefail

OUT_DIR="${1:-build/visual}"
mkdir -p "$OUT_DIR"

echo "› Running headless WKWebView layout invariants & snapshots → $OUT_DIR"
FOLIO_WRITE_SNAPSHOTS=1 FOLIO_SNAPSHOT_DIR="$PWD/$OUT_DIR" \
    swift test --filter VisualLayoutTests

# Optional full-window macOS capture if build/Folio.app is running in the GUI session
WID="$(python3 - <<'PY' 2>/dev/null || true
import Quartz
wins = Quartz.CGWindowListCopyWindowInfo(Quartz.kCGWindowListOptionOnScreenOnly, Quartz.kCGNullWindowID)
for w in wins or []:
    if w.get("kCGWindowOwnerName") == "Folio" and w.get("kCGWindowLayer") == 0:
        print(w["kCGWindowNumber"])
        break
PY
)"

if [[ -n "$WID" ]]; then
    echo "› Capturing live Folio window ($WID) → $OUT_DIR/live-window.png"
    screencapture -x -o -l "$WID" "$OUT_DIR/live-window.png" 2>/dev/null || \
        echo "  (live window capture skipped — Screen Recording permission not granted)"
fi

echo "✓ Visual snapshots ready in $OUT_DIR:"
ls -lh "$OUT_DIR"/*.png 2>/dev/null || true
