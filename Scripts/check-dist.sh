#!/usr/bin/env bash
#
# Asks macOS whether a downloaded Latent would open without a warning.
#
#   Scripts/check-dist.sh build/dist/Latent.dmg
#
# It works on a copy marked as quarantined, which is what a browser does to a
# download. The app is judged twice: inside the disk image, and after being
# copied out of it, as it is when someone drags it to Applications.
set -euo pipefail
[ -f "${1:-}" ] || { echo "usage: Scripts/check-dist.sh path/to/Latent.dmg" >&2; exit 2; }

WORK=$(mktemp -d)
MOUNT="$WORK/mount"
mkdir "$MOUNT"
trap 'hdiutil detach -quiet "$MOUNT" 2> /dev/null || true; rm -rf "$WORK"' EXIT

quarantine() { xattr -w com.apple.quarantine "0081;$(printf %x "$(date +%s)");Safari;" "$1"; }
judge() {
  local verdict
  verdict=$(spctl --assess -vv "${@:2}" 2>&1) || true
  if ! grep -q ': accepted' <<< "$verdict" || ! grep -q 'source=Notarized Developer ID' <<< "$verdict"; then
    printf '%s would bring up a warning:\n%s\n' "$1" "$verdict" >&2
    exit 1
  fi
  echo "  $1: accepted, notarized"
}

cp "$1" "$WORK/Latent.dmg"
quarantine "$WORK/Latent.dmg"
xcrun stapler validate -q "$WORK/Latent.dmg"
judge "Disk image" --type open --context context:primary-signature "$WORK/Latent.dmg"

hdiutil attach -quiet -nobrowse -readonly -mountpoint "$MOUNT" "$WORK/Latent.dmg"
judge "App in the image" --type execute "$MOUNT/Latent.app"

ditto "$MOUNT/Latent.app" "$WORK/Latent.app"
quarantine "$WORK/Latent.app"
xcrun stapler validate -q "$WORK/Latent.app"
codesign --verify --deep --strict "$WORK/Latent.app"
judge "App copied out" --type execute "$WORK/Latent.app"
