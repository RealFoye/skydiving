#!/bin/sh
# Build Skydiving.app and FixtureApp.app into app/build/.
#
#   scripts/bundle.sh                  release build, ad-hoc signature
#   FREEFALL_CONFIG=debug scripts/bundle.sh debug build (faster, smaller disk use)
#   FREEFALL_SIGN_ID="Developer ID Application: Name (TEAMID)" scripts/bundle.sh
#                                      Developer ID signature with hardened runtime
#                                      and a secure timestamp (ready to notarize)
#
# Notarization is a separate, manual step (xcrun notarytool); this script never
# uploads anything.
set -eu
cd "$(dirname "$0")/.."

CONFIG="${FREEFALL_CONFIG:-release}"
SIGN_ID="${FREEFALL_SIGN_ID:-}"
OUT="build"
# Keep previous local builds available when checking a redesign.
if [ -n "${FREEFALL_BUILD_NAME:-}" ]; then
  case "$FREEFALL_BUILD_NAME" in *[!A-Za-z0-9_-]*) echo "Invalid build name" >&2; exit 2 ;; esac
  OUT="build/$FREEFALL_BUILD_NAME"
  mkdir -p build
  mkdir "$OUT" || exit 1
fi
# A secure timestamp needs a certificate Apple's timestamp server accepts; a local one has none.
TIMESTAMP="--timestamp"
# FREEFALL_SIGN_TIMESTAMP=none: sign with FREEFALL_SIGN_ID but without a secure
# timestamp, for a local self-signed identity Apple's server would refuse.
if [ "${FREEFALL_SIGN_TIMESTAMP:-}" = none ]; then TIMESTAMP="--timestamp=none"; fi
sign() { codesign "$@"; }

echo "==> swift build -c $CONFIG (FreefallApp, FixtureApp, freefall-client)"
swift build -c "$CONFIG" --product FreefallApp
swift build -c "$CONFIG" --product FixtureApp
swift build -c "$CONFIG" --product freefall-client
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

make_app() {
  name="$1"; exe="$2"; plist="$3"; ents="$4"; icon="${5:-}"
  app="$OUT/$name.app"
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp "$BIN/$exe" "$app/Contents/MacOS/$name"
  cp "$plist" "$app/Contents/Info.plist"
  if [ -n "$icon" ]; then
    cp "$icon" "$app/Contents/Resources/$(basename "$icon")"
  fi
  if [ "$name" = Skydiving ]; then
    if [ -n "${SKYDIVING_LOCAL_BUILD_ID:-}" ]; then
      [ "${FREEFALL_BUILD_NAME:-}" = "skydiving-local-$SKYDIVING_LOCAL_BUILD_ID" ] || exit 2
      case "${SKYDIVING_LOCAL_VERSION:-}" in ''|0*|.*|*.|*..*|*[!0-9.]*) exit 2 ;; esac
      plutil -replace CFBundleVersion -string "$SKYDIVING_LOCAL_VERSION" "$app/Contents/Info.plist"
      plutil -insert SkydivingLocalBuildID -string "$SKYDIVING_LOCAL_BUILD_ID" "$app/Contents/Info.plist"
    fi
    # Localized permission prompts and names: en.lproj, zh-Hans.lproj.
    cp -R Resources/Localized/. "$app/Contents/Resources/"
    cp ../LICENSE ../THIRD_PARTY_NOTICES.md "$app/Contents/Resources/"
  fi
  printf 'APPL????' > "$app/Contents/PkgInfo"
  if [ -n "$SIGN_ID" ]; then
    sign --force --options runtime "$TIMESTAMP" --entitlements "$ents" --sign "$SIGN_ID" "$app"
  else
    codesign --force --options runtime --entitlements "$ents" --sign - "$app"
  fi
  codesign --verify --strict "$app"
  echo "    built $app ($(codesign -dv "$app" 2>&1 | grep -E '^(Identifier|Signature)' | tr '\n' ' '))"
}

mkdir -p "$OUT"
make_app "Skydiving" FreefallApp Resources/Freefall-Info.plist Resources/Freefall.entitlements Resources/AppIcon.icns
make_app "FixtureApp" FixtureApp Resources/FixtureApp-Info.plist Resources/FixtureApp.entitlements
# Keep notices beside the standalone CLI and the fixture as well.
cp ../LICENSE ../THIRD_PARTY_NOTICES.md "$OUT/"
# Headless client next to the apps, same signature.
cp "$BIN/freefall-client" "$OUT/freefall-client"
if [ -n "$SIGN_ID" ]; then
  sign --force --options runtime "$TIMESTAMP" --sign "$SIGN_ID" "$OUT/freefall-client"
else
  codesign --force --options runtime --sign - "$OUT/freefall-client"
fi

plutil -lint "$OUT/Skydiving.app/Contents/Info.plist" "$OUT/FixtureApp.app/Contents/Info.plist" >/dev/null
echo "==> done: $OUT/Skydiving.app $OUT/FixtureApp.app $OUT/freefall-client"
if [ -z "$SIGN_ID" ]; then
  echo "    ad-hoc signed; set FREEFALL_SIGN_ID to sign with a Developer ID (then notarize with xcrun notarytool)"
  echo "    after rebuilding, check the macOS permissions for this copy"
fi
