#!/usr/bin/env bash
#
# release.sh — build, sign, notarize, package, and publish a release to GitHub.
#
#   make release-local BUMP=patch       # or minor/major: next version after the last tag
#   make release-local VERSION=v0.1.0   # or exactly this one
#
# `make release` runs this same script on GitHub Actions (.github/workflows/release.yml,
# RELEASE.md); this is the local fallback.
#
# Steps:
#   1. Preflight: version is well-formed, unused, and follows the last tag; the
#      working tree is clean and pushed (a tag must name code others can get);
#      and `swift test` passes.
#   2. Clean release build of the .app, Developer ID–signed (scripts/package-app.sh).
#   3. Notarize + staple when credentials are available (.env). Skipped otherwise —
#      the artifacts still work, but downloaders hit Gatekeeper and must approve
#      the app by hand in System Settings → Privacy & Security.
#   4. Package: a .zip (ditto) and a .dmg (create-dmg, else hdiutil).
#   5. Upload both artifacts to a draft GitHub release, then tag and publish it,
#      so nothing public is ever missing a file. A run that stopped in 5 or 6
#      is finished by running it again.
#   6. Bump the Homebrew cask to the dmg GitHub serves (scripts/bump-cask.sh).
#
# Env knobs: VERSION (e.g. v0.1.0) or BUMP (patch|minor|major) · DRAFT=1 ·
#            FORCE_VERSION=1 · SKIP_TESTS=1 · VERIFY=1 (stop after packaging:
#            no tag, no release, no cask) · REQUIRE_SIGNED=1 (fail instead of
#            warn without Developer ID + notarization; CI sets it) · TAP (tap
#            checkout, default ~/Projects/active/homebrew-tap) · notarization
#            creds from .env (see .env.example) or the environment
set -euo pipefail

# An exported CDPATH makes `cd` echo its target, which would land in ROOT
# alongside the pwd and break every path below.
CDPATH=

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# Local credentials (gitignored; see .env.example). Notarization is on by
# default when these exist.
if [[ -f "$ROOT/.env" ]]; then
  set -a; source "$ROOT/.env"; set +a
fi

APP_NAME="${APP_NAME:?set APP_NAME (the Makefile and the release workflow do)}"
VERSION="${VERSION:-}"
BUMP="${BUMP:-}"
APP="$ROOT/build/$APP_NAME.app"
OUT="$ROOT/dist"
ARCH="$(uname -m)"
# Slug for filenames — the app name may contain a space ("Recall App").
SLUG="${APP_NAME// /-}"
TAP="${TAP:-$HOME/Projects/active/homebrew-tap}"

command -v gh >/dev/null || { echo "error: gh CLI required" >&2; exit 1; }

# 1. preflight ---------------------------------------------------------------
git fetch --tags --quiet origin 2>/dev/null || true
LAST_TAG="$(git tag -l 'v*' --sort=-v:refname | head -1)"

release_state() { # tag -> published, draft, or nothing; fails if GitHub can't say
  gh release list --limit 100 --json tagName,isDraft \
    --jq ".[] | select(.tagName == \"$1\") | if .isDraft then \"draft\" else \"published\" end"
}

# BUMP picks the version: the next patch/minor/major after the last tag. If
# the last tag is published but the cask still points at an older version, a
# previous release stopped short of the cask: finish that one instead.
if [[ -z "$VERSION" ]]; then
  [[ "$BUMP" =~ ^(patch|minor|major)$ ]] \
    || { echo "error: set BUMP=patch|minor|major or VERSION=v1.2.3" >&2; exit 1; }
  # The tag is pushed once the draft holds every file, so a last tag that isn't
  # published, or that the cask doesn't point at, is a release to finish first.
  if [[ -n "$LAST_TAG" && -z "${VERIFY:-}" ]]; then
    state="$(release_state "$LAST_TAG")"
    CASK_VERSION="$(./scripts/bump-cask.sh --current)"
    if [[ -z "$state" ]]; then
      echo "error: tag $LAST_TAG has no GitHub release. Release it by hand from that tag" >&2
      exit 1
    elif [[ "$state" == draft || "$CASK_VERSION" != "${LAST_TAG#v}" ]]; then
      echo "==> finishing $LAST_TAG (release: $state, cask: $CASK_VERSION)"
      [[ "$state" == published ]] || gh release edit "$LAST_TAG" --draft=false
      ./scripts/bump-cask.sh "$LAST_TAG"
      exit 0
    fi
  fi
  IFS=. read -r lm ln lp <<< "${LAST_TAG:-v0.0.0}"; lm="${lm#v}"
  case "$BUMP" in
    patch) VERSION="v$lm.$ln.$((lp + 1))" ;;
    minor) VERSION="v$lm.$((ln + 1)).0" ;;
    major) VERSION="v$((lm + 1)).0.0" ;;
  esac
fi
ZIP="$OUT/$SLUG-$VERSION-$ARCH.zip"
DMG="$OUT/$SLUG-$VERSION-$ARCH.dmg"

# VERSION is typed by hand and a tag is the permanent record of what shipped.
# Guard the two mistakes that record cannot recover from: reusing a version, and
# silently skipping one.
[[ "$VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || { echo "error: VERSION must look like v1.2.3 (got '$VERSION')" >&2; exit 1; }

state="$(release_state "$VERSION")"
if git rev-parse -q --verify "refs/tags/$VERSION" >/dev/null || [[ "$state" == published ]]; then
  echo "error: $VERSION already exists — releases are immutable; cut the next version" >&2
  exit 1
fi

if [[ -n "$LAST_TAG" ]]; then
  IFS=. read -r lm ln lp <<< "${LAST_TAG#v}"
  EXPECTED=("v$lm.$ln.$((lp + 1))" "v$lm.$((ln + 1)).0" "v$((lm + 1)).0.0")
  if [[ ! " ${EXPECTED[*]} " =~ " $VERSION " && -z "${FORCE_VERSION:-}" ]]; then
    echo "error: $VERSION does not follow $LAST_TAG — expected one of: ${EXPECTED[*]}" >&2
    echo "       (FORCE_VERSION=1 to skip a version deliberately)" >&2
    exit 1
  fi
fi

[[ -z "$(git status --porcelain)" ]] \
  || { echo "error: working tree is dirty — commit or stash before releasing" >&2; exit 1; }
git fetch --quiet origin main 2>/dev/null || true
if [[ -n "$(git log --oneline origin/main..HEAD 2>/dev/null)" ]]; then
  echo "error: HEAD is ahead of origin/main — push first, or the tag points at" >&2
  echo "       code nobody else has" >&2
  exit 1
fi

# Releases are immutable, so a red suite is one of the few things worth the
# minute it costs to find out here rather than after notarization. Only the
# SwiftPM suite: `make ios-test` needs a working simulator, and a broken one
# should not be able to block a macOS release. Run that by hand — RELEASE.md.
# The cask bump is the last step, after the tag and release are public; check
# now that it will be able to set the cask's minimum macOS.
./scripts/bump-cask.sh --check

if [[ -z "${SKIP_TESTS:-}" ]]; then
  echo "==> running the test suite"
  if ! swift test -Xswiftc -warnings-as-errors; then
    echo "error: tests failed — fix them, or SKIP_TESTS=1 to release anyway" >&2
    exit 1
  fi
else
  echo "==> skipping tests (SKIP_TESTS=1)"
fi

echo "==> releasing $APP_NAME $VERSION (previous: ${LAST_TAG:-none})"

# 2. build -------------------------------------------------------------------
echo "==> building $APP_NAME.app ($VERSION)"
mkdir -p "$OUT"
MARKETING_VERSION="${VERSION#v}" ./scripts/package-app.sh release

# The version is what a user sees in About: wrong is invisible to us and
# permanent to them. Assert it before anything is notarized, tagged, or shipped.
BUILT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
if [[ "$BUILT_VERSION" != "${VERSION#v}" ]]; then
  echo "error: built app says $BUILT_VERSION but this release is ${VERSION#v}" >&2
  echo "       (scripts/package-app.sh must honour \$MARKETING_VERSION)" >&2
  exit 1
fi
echo "    version: $BUILT_VERSION"

# A Developer ID signature is what lets a downloader open the app without
# right-click → Open. Warn loudly if we only managed ad-hoc.
# Capture first, then match: under `set -o pipefail`, grep -q exits at the first
# match and SIGPIPEs codesign, so the pipeline reports 141 and a correctly signed
# app looks unsigned.
SIG_INFO="$(codesign -dvv "$APP" 2>&1 || true)"
if grep -q 'Authority=Developer ID Application' <<<"$SIG_INFO"; then
  echo "    signed:  Developer ID"
else
  [[ -n "${REQUIRE_SIGNED:-}" ]] \
    && { echo "error: not Developer ID–signed (REQUIRE_SIGNED=1)" >&2; exit 1; }
  echo "    WARNING: not Developer ID–signed — downloaders will hit Gatekeeper" >&2
fi

# 3. notarize (optional) -----------------------------------------------------
# notarytool only accepts .zip/.dmg/.pkg uploads; stapler only writes tickets to
# the .app/.dmg — so submit and staple are deliberately separate steps.
#
# Auth: the App Store Connect key directly when .env provides one, else a
# notarytool keychain profile. Key-first, because reading back a keychain profile
# needs a GUI login session — store-credentials reports success in a headless
# shell (CI, an agent, ssh) and then the item is nowhere to be found.
NOTARY_KEY_PATH="${NOTARY_KEY_PATH/#\~/$HOME}"
if [[ -f "${NOTARY_KEY_PATH:-}" && -n "${NOTARY_KEY_ID:-}" && -n "${NOTARY_ISSUER:-}" ]]; then
  NOTARY_AUTH=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER")
  NOTARY_HOW="App Store Connect key $NOTARY_KEY_ID"
elif [[ -n "${NOTARY_PROFILE:-}" ]]; then
  NOTARY_AUTH=(--keychain-profile "$NOTARY_PROFILE")
  NOTARY_HOW="keychain profile $NOTARY_PROFILE"
fi

submit_for_notarization() {
  xcrun notarytool submit "$1" "${NOTARY_AUTH[@]}" --wait \
    || { echo "error: notarization of $1 was not accepted" >&2; exit 1; }
}

if [[ -n "${NOTARY_HOW:-}" ]]; then
  echo "==> notarizing the app ($NOTARY_HOW)"
  ditto -c -k --keepParent "$APP" "$OUT/notarize-upload.zip"
  submit_for_notarization "$OUT/notarize-upload.zip"
  rm -f "$OUT/notarize-upload.zip"
  xcrun stapler staple "$APP"
  spctl --assess -vv "$APP" 2>&1 | sed 's/^/      /'
elif [[ -n "${REQUIRE_SIGNED:-}" ]]; then
  echo "error: no notarization credentials (REQUIRE_SIGNED=1)" >&2
  exit 1
else
  echo "==> no notarization credentials (.env) — skipping notarization"
  echo "    (downloaders must approve the app in System Settings → Privacy & Security)"
fi

# 4. package -----------------------------------------------------------------
echo "==> packaging"
rm -f "$ZIP" "$DMG"
ditto -c -k --keepParent "$APP" "$ZIP"

if command -v create-dmg >/dev/null 2>&1; then
  create-dmg \
    --volname "$APP_NAME" \
    --window-size 660 420 \
    --icon-size 110 \
    --icon "$APP_NAME.app" 180 190 \
    --app-drop-link 480 190 \
    --hide-extension "$APP_NAME.app" \
    "$DMG" "$APP" >/dev/null
else
  echo "    (create-dmg not installed — plain dmg; brew install create-dmg for the styled one)"
  STAGE="$(mktemp -d)"
  cp -R "$APP" "$STAGE/"
  ln -s /Applications "$STAGE/Applications"
  hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
  rm -rf "$STAGE"
fi

if [[ -n "${NOTARY_HOW:-}" ]]; then
  echo "==> notarizing the dmg"
  submit_for_notarization "$DMG"
  xcrun stapler staple "$DMG"
fi

( cd "$OUT" && shasum -a 256 "$(basename "$ZIP")" "$(basename "$DMG")" > SHA256SUMS )
echo "    $(du -h "$ZIP" | cut -f1)  $ZIP"
echo "    $(du -h "$DMG" | cut -f1)  $DMG"

if [[ -n "${VERIFY:-}" ]]; then
  echo "✓ verified $APP_NAME $VERSION: built, signed, notarized, packaged; nothing tagged or published"
  exit 0
fi

# 5. draft, tag, publish -------------------------------------------------------
# Every file goes up to a draft first and the tag follows, so nothing public is
# ever missing a file (published releases are immutable). A draft with no tag
# is what a failed upload left behind: start it over.
[[ "$state" != draft ]] || gh release delete "$VERSION" --yes

echo "==> uploading $VERSION as a draft"
gh release create "$VERSION" "$ZIP" "$DMG" "$OUT/SHA256SUMS" --draft \
  --target "$(git rev-parse HEAD)" --title "$APP_NAME $VERSION" --generate-notes
if [[ -n "${DRAFT:-}" ]]; then
  echo "✓ $APP_NAME $VERSION is a draft. Publish it, then: ./scripts/bump-cask.sh $VERSION"
  exit 0
fi

echo "==> tagging and publishing $VERSION"
git tag -a "$VERSION" -m "$APP_NAME $VERSION"
git push --quiet origin "$VERSION"
gh release edit "$VERSION" --draft=false

# 6. cask ----------------------------------------------------------------------
./scripts/bump-cask.sh "$VERSION"

echo "✓ released $APP_NAME $VERSION (cask bumped)"
