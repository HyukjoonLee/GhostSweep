APP := build/GhostSweep.app
CORE := Sources/Scan.swift Sources/Actions.swift Sources/Cleanup.swift Sources/ProtectedRemoval.swift
SWIFTFLAGS := -swift-version 5 -target $(shell uname -m)-apple-macosx11.0

.PHONY: all test scan run
all: $(APP)/Contents/MacOS/GhostSweep

$(APP)/Contents/MacOS/GhostSweep: $(CORE) Sources/GhostSweep.swift Info.plist build/AppIcon.icns Makefile
	mkdir -p $(APP)/Contents/MacOS
	mkdir -p $(APP)/Contents/Resources
	cp Info.plist $(APP)/Contents/Info.plist
	cp build/AppIcon.icns $(APP)/Contents/Resources/AppIcon.icns
	swiftc $(SWIFTFLAGS) -O $(CORE) Sources/GhostSweep.swift -o $@
	codesign --force --sign - $(APP)
	codesign --verify --strict $(APP)

build/AppIcon.icns: Assets/AppIcon.png Makefile
	mkdir -p build/AppIcon.iconset
	@set -e; for size in 16 32 128 256 512; do \
		sips -z $$size $$size $< --out "build/AppIcon.iconset/icon_$${size}x$${size}.png" >/dev/null; \
		sips -z $$((size*2)) $$((size*2)) $< --out "build/AppIcon.iconset/icon_$${size}x$${size}@2x.png" >/dev/null; \
	done
	iconutil --convert icns --output $@ build/AppIcon.iconset

build/tests: $(CORE) Tests/main.swift
	mkdir -p build
	swiftc $(SWIFTFLAGS) $(CORE) Tests/main.swift -o $@

test: build/tests
	./build/tests

scan: all
	$(APP)/Contents/MacOS/GhostSweep --scan

run: all
	open $(APP)
