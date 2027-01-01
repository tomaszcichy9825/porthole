.DEFAULT_GOAL := help
BLOOD ?= $(shell command -v blood || echo $(HOME)/.blood/bin/blood)
APP := desktop/build/Porthole.app
MOCK := http://localhost:5055
# Your Developer ID certificate if the keychain has one, otherwise ad-hoc. After an ad-hoc rebuild
# macOS asks again for Keychain access.
IDENTITY ?= $(or $(shell security find-identity -v -p codesigning 2>/dev/null | awk '/Developer ID Application/ {print $$2; exit}'),-)

.PHONY: help app icon run install test selfcheck logincheck mock release

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}'

app: ## Build desktop/build/Porthole.app
	@mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cd desktop && $(BLOOD) build porthole.main.main -o build/Porthole.app/Contents/MacOS/Porthole
	cp desktop/Info.plist $(APP)/Contents/Info.plist
	cp desktop/icon.icns $(APP)/Contents/Resources/icon.icns
	codesign --force --options runtime $(if $(filter -,$(IDENTITY)),,--timestamp) --sign "$(IDENTITY)" $(APP)

icon: ## Make desktop/icon.icns from assets/brand/icon.svg
	rm -rf desktop/build/icon.iconset && mkdir -p desktop/build/icon.iconset
	swift desktop/tools/icon.swift assets/brand/icon.svg desktop/build/icon.iconset
	iconutil -c icns desktop/build/icon.iconset -o desktop/icon.icns

run: app ## Build and open the app
	open $(APP)

# Your own Applications folder when the shared one needs an administrator.
DEST ?= $(if $(shell test -w /Applications && echo yes),/Applications,$(HOME)/Applications)
install: app ## Copy the app to the Applications folder
	@! pgrep -qf '^$(DEST)/Porthole.app/' || (echo "Porthole is running from $(DEST). Quit it first." && exit 1)
	mkdir -p "$(DEST)" && rm -rf "$(DEST)/Porthole.app"
	cp -R $(APP) "$(DEST)/Porthole.app"

test: ## Run the unit tests
	cd desktop && $(BLOOD) check && $(BLOOD) test

mock: ## Serve generated footage on localhost:5055 (needs ffmpeg)
	python3 desktop/tools/mock_frigate.py

selfcheck: ## Drive the app against a running `make mock` and check every picture
	cd desktop && mkdir -p build && $(BLOOD) build porthole.selfcheck.main -o build/selfcheck && PORTHOLE_SERVER=$(MOCK) build/selfcheck hands && PORTHOLE_SERVER=$(MOCK) build/selfcheck

FRAMEWORKS := AppKit AVFoundation CoreMedia CoreVideo ImageIO VideoToolbox Security QuartzCore
logincheck: ## Check signing in against `mock_frigate.py --port 5056 --auth demo:porthole-test`
	mkdir -p desktop/build
	clang -std=c23 -fobjc-arc desktop/media/login_check.m -o desktop/build/logincheck $(addprefix -framework ,$(FRAMEWORKS))
	desktop/build/logincheck

release: ## Tag and push a release. Usage: make release V=0.2.0
	@test -n "$(V)" || (echo "usage: make release V=x.y.z" && exit 1)
	git tag -a v$(V) -m "v$(V)"
	git push origin v$(V)
