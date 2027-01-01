#!/usr/bin/env bash
#
# Builds the download: Latent.app for Apple silicon and Intel, signed with the
# Developer ID of Antipode Technologies Inc., notarized by Apple, in a disk
# image that is notarized too. Run it with `make dist`. It publishes nothing.
#
#   build/dist/Latent.dmg
#   build/dist/Latent.dmg.sha256
#
# This is for whoever publishes Latent. To build a copy for yourself, use
# `make app`, which needs no certificate.
#
# Notarization needs App Store Connect credentials, found in this order:
#   1. ASC_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID in the environment
#   2. the same three from ~/.config/antipode/load-secrets.sh
#   3. a notarytool keychain profile, named by NOTARY_PROFILE (latent-notary)
set -euo pipefail
cd "$(dirname "$0")/.."

TEAM=3PYA7W8KLK
IDENTITY="Developer ID Application: Antipode Technologies Inc. ($TEAM)"
PROFILE="${NOTARY_PROFILE:-latent-notary}"
SECRETS="$HOME/.config/antipode/load-secrets.sh"
DERIVED=build/release
DIST=build/dist
APP="$DIST/Latent.app"
DMG="$DIST/Latent.dmg"

say() { printf '\n%s\n' "$*"; }
die() { printf '%s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- checks first

command -v xcodegen > /dev/null || die "XcodeGen is missing. Run: brew install xcodegen"

[ -z "$(git status --porcelain -- App Sources Package.swift project.yml)" ] \
  || die "The app has uncommitted changes. Commit them, so a release is a commit you can point at."

security find-identity -v -p codesigning | grep -qF "$IDENTITY" \
  || die "The keychain has no valid certificate named \"$IDENTITY\"."

# Only these three are read out. The file also holds keys a build has no use for.
if [ -z "${ASC_KEY_PATH:-}" ] && [ -f "$SECRETS" ]; then
  IFS='|' read -r ASC_KEY_PATH ASC_KEY_ID ASC_ISSUER_ID < <(
    # shellcheck disable=SC1090
    source "$SECRETS" > /dev/null 2>&1 || true
    printf '%s|%s|%s\n' "${ASC_KEY_PATH:-}" "${ASC_KEY_ID:-}" "${ASC_ISSUER_ID:-}"
  )
fi
if [ -f "${ASC_KEY_PATH:-}" ] && [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ]; then
  NOTARY=(--key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
else
  NOTARY=(--keychain-profile "$PROFILE")
fi
# Asked before the build, so a bad credential costs seconds and not minutes.
if ! problem=$(xcrun notarytool history "${NOTARY[@]}" 2>&1); then
  printf '%s\n' "$problem" >&2
  die "
Apple did not accept the notarization credentials, or there are none. Store
them in the keychain with this command, which asks for each value:

  xcrun notarytool store-credentials $PROFILE --team-id $TEAM

Then run make dist again."
fi

# ----------------------------------------------------------------------- build

say "Building"
xcodegen generate --quiet
rm -rf "$DIST"
mkdir -p "$DIST"
# Without the last setting Xcode adds an entitlement that lets a debugger
# attach, and Apple refuses to notarize an app that has it.
xcodebuild -quiet -project Latent.xcodeproj -scheme Latent -configuration Release \
  -derivedDataPath "$DERIVED" -destination 'generic/platform=macOS' \
  ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" DEVELOPMENT_TEAM="$TEAM" \
  ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS=--timestamp \
  CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
  clean build
ditto "$DERIVED/Build/Products/Release/Latent.app" "$APP"

VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
codesign --verify --deep --strict "$APP"
SIGNATURE=$(codesign -dvv "$APP" 2>&1)
grep -qF "Authority=$IDENTITY" <<< "$SIGNATURE" || die "The app is not signed with the Developer ID."
grep -q 'flags=.*runtime' <<< "$SIGNATURE" || die "The app was built without the hardened runtime."
ARCHS_BUILT=$(lipo -archs "$APP/Contents/MacOS/Latent")
for a in arm64 x86_64; do
  grep -qw "$a" <<< "$ARCHS_BUILT" || die "The app has no $a code, only: $ARCHS_BUILT"
done
echo "Latent $VERSION, $ARCHS_BUILT, from commit $(git rev-parse --short HEAD)"

# -------------------------------------------------------------------- notarize

# The app and the disk image each need their own ticket. The image is what
# someone downloads, and the app is what is left once the image is thrown away.
notarize() {
  local out id
  out=$(xcrun notarytool submit "$1" "${NOTARY[@]}" --wait --timeout 60m 2>&1) || true
  if ! grep -q 'status: Accepted' <<< "$out"; then
    printf '%s\n' "$out" >&2
    id=$(awk '$1 == "id:" { print $2; exit }' <<< "$out")
    [ -z "$id" ] || xcrun notarytool log "$id" "${NOTARY[@]}" >&2 || true
    die "Apple did not notarize $1."
  fi
}

say "Notarizing the app. Apple usually takes a few minutes."
ditto -c -k --keepParent "$APP" "$DIST/app.zip"
notarize "$DIST/app.zip"
rm "$DIST/app.zip"
xcrun stapler staple -q "$APP"

say "Making the disk image and notarizing it"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Latent.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname Latent -srcfolder "$STAGE" -fs HFS+ -format UDZO "$DMG"
codesign --sign "$IDENTITY" --timestamp "$DMG"
notarize "$DMG"
xcrun stapler staple -q "$DMG"

# ----------------------------------------------------------------------- check

say "Opening it the way a download is opened"
Scripts/check-dist.sh "$DMG"

(cd "$DIST" && shasum -a 256 Latent.dmg > Latent.dmg.sha256)
say "Ready: $DMG ($(stat -f %z "$DMG" | awk '{ printf "%.1f MB", $1 / 1000000 }'))"
