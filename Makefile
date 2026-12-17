APP_NAME := Folio
APP := build/$(APP_NAME).app
DEST := /Applications/$(APP_NAME).app

.PHONY: build run test visual app open install release release-verify release-local clean

build: ## Compile the SwiftPM target
	swift build

run: ## Run straight from SwiftPM (dev loop)
	swift run

test: ## Run the test suite (including headless WKWebView layout invariants)
	swift test

visual: ## Render visual PNG snapshots to build/visual/ for inspection
	./scripts/visual-check.sh build/visual

app: ## Package build/Folio.app with the bundle id
	./scripts/package-app.sh release

open: app ## Package then launch the .app
	open "$(APP)"

LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

install: app ## Build, package, and install to /Applications
	@pkill -9 -x Folio 2>/dev/null || true
	@pkill -9 -f "$(APP_NAME).app" 2>/dev/null || true
	@rm -rf "$(DEST)"
	@ditto "$(APP)" "$(DEST)"
	@rm -rf "$(APP)"
	@"$(LSREGISTER)" -f "$(DEST)" 2>/dev/null || true
	@echo "✓ installed → $(DEST)"

BUMP ?= patch

release: ## Release on GitHub Actions: next version (BUMP=minor|major, or VERSION=v1.2.3), cask bumped
	@BUMP="$(BUMP)" VERSION="$(VERSION)" ./scripts/gh-release.sh

release-verify: ## GitHub dry run: build, sign, notarize, package the next version; publish nothing
	@VERIFY=1 BUMP="$(BUMP)" VERSION="$(VERSION)" ./scripts/gh-release.sh

release-local: ## Fallback: the same release from this Mac (Developer ID + .env)
	@APP_NAME="$(APP_NAME)" BUMP="$(BUMP)" VERSION="$(VERSION)" ./scripts/release.sh

clean: ## Remove build artifacts
	rm -rf .build build build-ios dist
