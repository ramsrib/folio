# Releasing Folio

Releases are Developer ID–signed, notarized by Apple, and published to
[GitHub Releases](https://github.com/ramsrib/folio/releases) as a stapled
`.dmg` and `.zip` (Apple Silicon), then installed via
[Homebrew](https://github.com/ramsrib/homebrew-tap) (`brew install --cask ramsrib/tap/folio`).

```sh
make release                  # next patch after the last tag, released and the cask bumped
make release BUMP=minor       # or major
make release VERSION=v1.2.3   # exactly this version
make release-verify           # build, sign, notarize, package the next version; publish nothing
```

That one command runs the release on GitHub Actions and follows it to the end:
no version to type, nothing to edit, no signing key needed on the machine you
run it from. It releases `origin/main`, so it refuses while you have commits
that are not pushed. Without a checkout, `gh workflow run release -R
ramsrib/folio` does the same (`-f bump=minor`, `-f version=v1.2.3`,
`-f verify=true`); `gh run watch -R ramsrib/folio` follows it.

The preflight runs `swift test` and stops on a failure, so a red suite never
reaches notarization (`SKIP_TESTS=1 make release-local` overrides it, from a
Mac).

## What a release does

`.github/workflows/release.yml` runs `scripts/release.sh` on a GitHub-hosted Mac
(the `xcode-27` runner, as temple and abra):

1. **Version.** The next patch/minor/major after the last `v*` tag, or the exact
   `VERSION`. A given `VERSION` must be unused and follow the last tag
   (`FORCE_VERSION=1` to skip one deliberately, from a Mac).
2. **Preflight.** The tree is clean and pushed: a tag must name code others can
   fetch. `swift test` passes: a release is immutable, so the minute
   the suite costs here beats finding out after notarization.
3. **Build.** Clean release build of `Folio.app`, Developer ID–signed. The
   script asserts the built `CFBundleShortVersionString` equals the version
   being released: a wrong version in About is invisible to us and permanent
   to the user.
4. **Notarize.** Submits the app, staples the ticket, and runs `spctl --assess`
   so the log shows Gatekeeper's verdict before anything is published. In CI
   (`REQUIRE_SIGNED=1`) a missing Developer ID signature or notarization stops
   the release; from a Mac without them it only warns.
5. **Package.** A `.zip` (ditto) and a `.dmg` (create-dmg, else hdiutil). The
   dmg is notarized and stapled too: the ticket must be on the artifact people
   download. `make release-verify` stops here and keeps both as a run artifact
   for 14 days (`gh run download <run-id>`).
6. **Publish.** Uploads both artifacts to a draft release, then pushes the
   tag and publishes it, so nothing public is ever missing a file.
7. **Cask.** `scripts/bump-cask.sh` sets `Casks/folio.rb` in the tap to the
   new version, the release's minimum macOS (`depends_on macos:`, read from
   `LSMinimumSystemVersion` at the tag) and the sha256 of the dmg GitHub serves (what brew downloads
   and verifies), then commits `folio: bump cask to X.Y.Z` and pushes.

**A run that fails partway** is finished by running `make release` again.
Before the tag exists it starts over (deleting a draft a failed upload left);
after that it publishes the draft or bumps the cask, whichever is missing.
`scripts/bump-cask.sh vX.Y.Z` bumps the cask by hand. Releases are immutable
once published, and `v*` tags can't be moved or deleted (a tag ruleset): to
fix a bad release, cut the next patch version.

**Run `make release-verify`** after setting or renewing any secret, or after
changing the workflow or `scripts/release.sh`.

## Releasing from GitHub: secrets

They live in the `release` environment, which only `main` may deploy to, so a
workflow on another branch can't read them. Set them from the Mac that holds
the Developer ID key, with `gh secret set NAME --env release -R ramsrib/folio`
(the same certificate and notary key as abra and temple):

| Secret | Value |
|---|---|
| `DEVELOPER_ID_P12` | the Developer ID Application identity (cert + private key) only, as `.p12`, base64 |
| `DEVELOPER_ID_P12_PASSWORD` | the `.p12`'s password |
| `NOTARY_KEY_P8` | the App Store Connect API key (`AuthKey_<id>.p8`) |
| `NOTARY_KEY_ID` / `NOTARY_ISSUER` | its Key ID / Issuer ID |
| `TAP_DEPLOY_KEY` | private half of the write deploy key "folio-release cask bump (CI)" on `ramsrib/homebrew-tap` |

The workflow refuses to run, before building, until all six are set.

**The Developer ID certificate expires 2027-02-01.** After renewing it,
re-export and re-set the two `DEVELOPER_ID_P12*` secrets (`--env release`) here and in every
other repo that releases with it (abra, temple, tarp), then run a verify. The
export and the commands for the rest are in abra's `NOTES.md`, "Releasing from
GitHub: secrets". The keychain export holds every identity; keep only the
Developer ID one and re-pack it with `openssl pkcs12 -export -legacy`, which
`security import` on the runner accepts.

## Releasing from a Mac

`make release-local` (same `BUMP` / `VERSION`) runs the same
`scripts/release.sh` here, cask bump included: the fallback when GitHub Actions
is not an option. It needs:

- a *Developer ID Application* certificate in the login keychain
  (`security find-identity -v -p codesigning`); `scripts/package-app.sh` finds
  it, falling back to Apple Development and then ad-hoc, with a warning;
- an App Store Connect key in `.env` (`cp .env.example .env`; gitignored);
  without it notarization is skipped with a warning;
- `brew install create-dmg` for the styled dmg (else a plain one);
- `gh`, authenticated, and a clean checkout of `ramsrib/homebrew-tap` at
  `~/Projects/active/homebrew-tap` (or `TAP=`).

`DRAFT=1 make release-local` creates a draft release and leaves the cask alone:
publish the draft, then `scripts/bump-cask.sh vX.Y.Z`.

## Versioning

Semantic versioning, `v`-prefixed tags. The version lives only in the tag:
`scripts/package-app.sh` writes it into the app's Info.plist at build time.
