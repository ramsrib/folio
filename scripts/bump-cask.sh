#!/usr/bin/env bash
#
# bump-cask.sh — point the Homebrew cask at a published release.
#
#   scripts/bump-cask.sh v0.1.0     # set version + sha256, commit, push the tap
#   scripts/bump-cask.sh --current  # print the version the cask points at
#   scripts/bump-cask.sh --check    # resolve this checkout's minimum macOS, or fail
#
# The sha256 is of the dmg GitHub serves at the cask's own url, the file brew
# downloads and verifies, not of a local copy. scripts/release.sh runs this as
# its last step; run it by hand to finish a release that stopped short.
# It also sets `depends_on macos:` to the release's own LSMinimumSystemVersion
# (read from scripts/package-app.sh at the release tag), so the cask can never
# offer a build to a macOS it doesn't run on, or turn away one it does.
# TAP: the ramsrib/homebrew-tap checkout (default ~/Projects/active/homebrew-tap).
set -euo pipefail
CDPATH=
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

CASK="folio"
TAP="${TAP:-$HOME/Projects/active/homebrew-tap}"
FILE="$TAP/Casks/$CASK.rb"
[[ -f "$FILE" ]] || { echo "error: no cask at $FILE (set TAP to the homebrew-tap checkout)" >&2; exit 1; }

current() { sed -nE 's/^  version "(.*)"$/\1/p' "$FILE"; }
if [[ "${1:-}" == --current ]]; then
  current
  exit 0
fi

# Homebrew's symbol (27 → golden_gate) for the LSMinimumSystemVersion in the
# package-app.sh text on stdin. A failure must say why: under `set -e` a bare
# failing command substitution would exit without a word.
macos_symbol() {
  local min symbol
  min="$(sed -nE 's#.*<key>LSMinimumSystemVersion</key><string>([0-9]+)(\.[0-9]+)*</string>.*#\1#p')" || true
  [[ "$min" =~ ^[0-9]+$ ]] \
    || { echo "error: no LSMinimumSystemVersion in scripts/package-app.sh" >&2; return 1; }
  symbol="$(brew ruby -e 'puts MacOSVersion::SYMBOLS.key(ARGV.fetch(0))' "$min" 2>/dev/null | tail -1)" || true
  [[ "$symbol" =~ ^[a-z_]+$ ]] \
    || { echo "error: Homebrew has no symbol for macOS $min (brew update?)" >&2; return 1; }
  echo "$symbol"
}

# release.sh runs this before tagging, so a cask that can't be bumped stops the
# release while nothing is published yet.
if [[ "${1:-}" == --check ]]; then
  symbol="$(macos_symbol < "$REPO_ROOT/scripts/package-app.sh")"
  echo "==> cask will require macOS $symbol"
  exit 0
fi

VERSION="${1:?usage: bump-cask.sh vX.Y.Z | --current}"
[[ "$VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || { echo "error: version must look like v1.2.3 (got '$VERSION')" >&2; exit 1; }
V="${VERSION#v}"

[[ -z "$(git -C "$TAP" status --porcelain)" ]] \
  || { echo "error: $TAP has uncommitted changes" >&2; exit 1; }
git -C "$TAP" pull --quiet --ff-only

# The minimum macOS of the code at this tag. A draft published by hand gets
# its tag on GitHub, so fetch it.
git -C "$REPO_ROOT" fetch --quiet origin "refs/tags/$VERSION:refs/tags/$VERSION" 2>/dev/null || true
MACOS_SYMBOL="$(git -C "$REPO_ROOT" show "$VERSION:scripts/package-app.sh" | macos_symbol)"
current_macos() { sed -nE 's/^  depends_on macos: :(.*)$/\1/p' "$FILE"; }

if [[ "$(current)" == "$V" && "$(current_macos)" == "$MACOS_SYMBOL" ]]; then
  echo "==> cask $CASK already at $V (macOS $MACOS_SYMBOL)"
  exit 0
fi

URL_TEMPLATE="$(sed -nE 's/^  url "(.*)"$/\1/p' "$FILE")"
URL="${URL_TEMPLATE//\#\{version\}/$V}"
[[ "$URL" =~ ^https://github\.com/([^/]+/[^/]+)/releases/download/([^/]+)/([^/]+)$ ]] \
  || { echo "error: cask url is not a GitHub release download: $URL" >&2; exit 1; }
REPO="${BASH_REMATCH[1]}" TAG="${BASH_REMATCH[2]}" ASSET="${BASH_REMATCH[3]}"

echo "==> hashing $ASSET as GitHub serves it"
SHA="$(gh release download "$TAG" -R "$REPO" -p "$ASSET" -O - | shasum -a 256 | cut -d' ' -f1)"
# e3b0c442… is the sha256 of nothing: an empty download must never reach the cask.
[[ "$SHA" =~ ^[0-9a-f]{64}$ && "$SHA" != e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 ]] \
  || { echo "error: could not download $ASSET from $REPO $TAG" >&2; exit 1; }

sed -i '' -E \
  -e "s/^  version \".*\"$/  version \"$V\"/" \
  -e "s/^  sha256 \".*\"$/  sha256 \"$SHA\"/" \
  -e "s/^  depends_on macos: :.*$/  depends_on macos: :$MACOS_SYMBOL/" \
  "$FILE"
(
  cd "$TAP"
  if command -v brew >/dev/null; then brew style "Casks/$CASK.rb"; fi
  git add "Casks/$CASK.rb"
  git commit --quiet -m "$CASK: bump cask to $V"
  git push --quiet
)
echo "==> cask $CASK → $V (macOS $MACOS_SYMBOL+, sha256 $SHA), pushed"
