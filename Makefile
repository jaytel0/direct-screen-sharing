SHELL := /bin/bash
export MACOSX_DEPLOYMENT_TARGET = 14.0
APP := build/bundle
SPARKLE := -F build/sparkle -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks
CORE := Sources/Bridge.swift Sources/Pairing.swift Sources/Role.swift Sources/Discovery.swift Sources/Transport.swift Sources/Frames.swift Sources/ScreenTiles.swift Sources/Input.swift Sources/Shortcuts.swift Sources/Maintenance.swift
DISPLAY := Sources/Performance.swift Sources/Presentation.swift
DOCK_ICONS := $(addprefix Art/,StudioDisplay.png MacMini.png iMac.png MacBook.png)
.PHONY: all test clean
all: build/app.stamp

build/Tiles.o: Sources/Tiles.c Sources/Tiles.h Makefile
	@mkdir -p build
	clang -target arm64-apple-macos14.0 -Wall -Wextra -O3 -c $< -o $@

build/sparkle/.verified: Scripts/sparkle.sh
	bash Scripts/sparkle.sh

build/Virtual.o: Sources/Virtual.m Sources/Virtual.h Sources/Tiles.h Makefile
	@mkdir -p build
	clang -target arm64-apple-macos14.0 -O2 -fobjc-arc -c $< -o $@

build/app.stamp: build/Tiles.o build/Virtual.o build/sparkle/.verified Sources/* Resources/*.lproj/*.strings Info.plist Makefile Icon.swift Scripts/sign.sh $(DOCK_ICONS)
	@mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	swiftc -target arm64-apple-macos14.0 -swift-version 5 -whole-module-optimization -O -import-objc-header Sources/Virtual.h Sources/*.swift build/Virtual.o build/Tiles.o $(SPARKLE) -o "$(APP)/Contents/MacOS/DirectScreenSharing"
	@set -e; for lang in Resources/*.lproj; do \
		mkdir -p "$(APP)/Contents/$$lang"; \
		cp "$$lang/Localizable.strings" "$$lang/InfoPlist.strings" "$(APP)/Contents/$$lang/"; \
	done
	cp Info.plist "$(APP)/Contents/"
	swift Icon.swift
	iconutil -c icns build/App.iconset -o "$(APP)/Contents/Resources/App.icns"
	cp $(DOCK_ICONS) "$(APP)/Contents/Resources/"
	cp build/sparkle/LICENSE "$(APP)/Contents/Resources/Sparkle-LICENSE"
	@set -e; tmp=$$(mktemp -d); trap 'rm -r "$$tmp"' EXIT; \
	app="$$tmp/Direct Screen Sharing.app"; \
	ditto --noextattr --norsrc "$(APP)" "$$app"; \
	ditto --noextattr --norsrc build/sparkle/Sparkle.framework "$$app/Contents/Frameworks/Sparkle.framework"; \
	bash Scripts/sign.sh "$$app" -; \
	stage=$$(mktemp -d build/.stage.XXXXXXXX); \
	trap 'rm -r "$$tmp" "$$stage"' EXIT; \
	ditto --noextattr --norsrc "$$app" "$$stage/Direct Screen Sharing.app"; \
	if test -e "build/Direct Screen Sharing.app"; then mv "build/Direct Screen Sharing.app" "$$stage/old.app"; fi; \
	if ! mv "$$stage/Direct Screen Sharing.app" build/; then \
		if test -e "$$stage/old.app"; then mv "$$stage/old.app" "build/Direct Screen Sharing.app"; fi; \
		exit 1; \
	fi
	@touch $@

test: build/Tests
	build/Tests

build/Tests: build/Tiles.o $(CORE) $(DISPLAY) Sources/Appearance.swift Tests/*.swift $(DOCK_ICONS)
	@mkdir -p build
	swiftc -target arm64-apple-macos14.0 -swift-version 5 -whole-module-optimization -O -import-objc-header Sources/Tiles.h $(CORE) $(DISPLAY) Sources/Appearance.swift build/Tiles.o Tests/*.swift -o $@

clean:
	rm -rf build

.PHONY: benchmark
benchmark: build/Drag
	build/Drag

build/Drag: build/Tiles.o $(CORE) Benchmarks/Drag.swift
	swiftc -target arm64-apple-macos14.0 -swift-version 5 -whole-module-optimization -O -import-objc-header Sources/Tiles.h $(CORE) build/Tiles.o Benchmarks/Drag.swift -o $@

.PHONY: benchmark-display benchmark-capture
HZ ?= 60
benchmark-display: build/Display
	build/Display $(HZ)

benchmark-capture: build/Display
	build/Display capture $(HZ)

build/Display: build/Tiles.o build/Virtual.o $(CORE) $(DISPLAY) Benchmarks/Display.swift Benchmarks/Capture.swift
	swiftc -target arm64-apple-macos14.0 -swift-version 5 -whole-module-optimization -O -import-objc-header Sources/Virtual.h $^ -o $@

build/Verify: Release/Verify.swift
	@mkdir -p build
	swiftc -target arm64-apple-macos14.0 $< -o $@

build/Probe: Integration/UpdateProbe.swift Sources/Maintenance.swift Sources/Updates.swift build/sparkle/.verified
	swiftc -target arm64-apple-macos14.0 -swift-version 5 $(filter %.swift,$^) $(SPARKLE) -o $@

.PHONY: test-update
test-update: build/Probe build/Verify
	python3 Integration/update.py

.PHONY: release
release:
	python3 Scripts/release.py stage
