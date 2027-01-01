SHELL := /bin/bash

.PHONY: test test-app test-all test-image app run dist icon clean

# Signed for this Mac only, so that building needs no Apple developer account.
LOCAL := CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= ENABLE_HARDENED_RUNTIME=NO
XCODE := xcodebuild -project Latent.xcodeproj -scheme Latent -derivedDataPath build/local -destination 'platform=macOS' $(LOCAL)
BUILT := build/local/Build/Products/Release/Latent.app

# The engine. Needs no Xcode project. It makes its own test cards as disk images.
test:
	swift test

# The app, tested from the inside with its windows off screen.
test-app:
	xcodegen generate
	$(XCODE) test

test-all: test test-app

# Scans a copy of a card and prints what it finds and how fast. Changes nothing.
test-image:
	@test -n "$(IMAGE)" || { echo "usage: make test-image IMAGE=card.img"; exit 1; }
	LATENT_IMAGE="$(abspath $(IMAGE))" swift test -c release -Xswiftc -enable-testing --filter realImage

# The Mac app. Needs Xcode 26 or later and `brew install xcodegen`.
app:
	xcodegen generate
	$(XCODE) -configuration Release build
	@echo "Built $(BUILT)"

run: app
	open "$(BUILT)"

# The download: signed, notarized and ready to publish, in build/dist. Needs the
# Antipode Technologies certificate. Everyone else wants `make app`.
dist:
	Scripts/make-dist.sh

icon:
	swift Scripts/make-icon.swift

clean:
	rm -rf .build build Latent.xcodeproj
