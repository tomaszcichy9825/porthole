.DEFAULT_GOAL := help
BLOOD ?= $(shell command -v blood || echo $(HOME)/.blood/bin/blood)
APP := desktop/build/Porthole.app
MOCK := http://localhost:5055
# Ad-hoc by default. macOS then asks again for Keychain access after each rebuild; pass
# IDENTITY="Apple Development: ..." to avoid that.
IDENTITY ?= -

.PHONY: help app icon run install test selfcheck logincheck mock release

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}'

app: ## Build desktop/build/Porthole.app
	@mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cd desktop && $(BLOOD) build porthole.main.main -o build/Porthole.app/Contents/MacOS/Porthole
	cp desktop/Info.plist $(APP)/Contents/Info.plist
	cp desktop/icon.icns $(APP)/Contents/Resources/icon.icns
	codesign --force --sign "$(IDENTITY)" $(APP)

icon: ## Make desktop/icon.icns from assets/brand/icon.svg
	rm -rf desktop/build/icon.iconset && mkdir -p desktop/build/icon.iconset
	swift desktop/tools/icon.swift assets/brand/icon.svg desktop/build/icon.iconset
	iconutil -c icns desktop/build/icon.iconset -o desktop/icon.icns

run: app ## Build and open the app
	open $(APP)

install: app ## Copy the app to /Applications
	rm -rf /Applications/Porthole.app
	cp -R $(APP) /Applications/Porthole.app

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
