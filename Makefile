.PHONY: app release release-developer release-check bump test-update run test e2e corpus snapshots driver driver-install browser-host clean

app:            ## Build and sign build/ToneDown.app
	./scripts/build-app.sh

release:        ## Developer ID DMG, update zip and appcast, notarized and stapled, to dist/ (needs NOTARY_PROFILE)
	./scripts/release.sh

release-developer: ## The free developer build (no licence, no Family setup), with its own update feed, to dist/
	DEVELOPER_BUILD=1 ./scripts/release.sh

release-check:  ## Say what a release still needs (certificate, notary credentials, update feed, Sparkle key)
	./scripts/release.sh --check

bump:           ## Raise the build number; `make bump VERSION=1.1` also sets the version
	./scripts/bump-version.sh $(VERSION)

test-update:    ## Sparkle update from 1.0 to 1.1 on 127.0.0.1, then a zip with a bad signature
	./scripts/test-update.sh

run: app        ## Build and launch the app
	open build/ToneDown.app

test:           ## Unit tests (filter, timing parser, real-time core) + driver harness
	swift test
	./scripts/build-driver.sh --test

driver:         ## Build and sign build/ToneDown.driver (the picture-sync audio driver)
	./scripts/build-driver.sh

driver-install: ## Install the driver into /Library/Audio/Plug-Ins/HAL (sudo; restarts Core Audio)
	./scripts/build-driver.sh --install

browser-host:   ## Register the extension's native messaging host with Chrome, Brave, Edge and Arc
	./scripts/install-browser-host.sh

corpus:         ## Generate spoken test clips into build/corpus
	./scripts/make-test-corpus.sh

e2e:            ## Real-time simulation over the corpus, then check what leaked
	./scripts/e2e.sh

snapshots:      ## Render every screen to build/snapshots for design review
	swift build --product ToneDown
	.build/debug/ToneDown --snapshot build/snapshots

clean:
	rm -rf .build build
