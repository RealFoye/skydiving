#!/bin/sh
# Local release verification fixture only. No download or app launch.
set -eu
[ -n "${FREEFALL_INSTALL_DIR:-}" ] && [ "${FREEFALL_NO_OPEN:-}" = 1 ] || {
  echo "unrendered template: use scripts/install.sh from source" >&2
  exit 2
}
# {{REPO_SLUG}} is intentionally never filled in this fixture.
# Git Bash normalizes HOME and TMPDIR but leaves custom variables in Win32
# format. Compare both paths in the same namespace before allowing writes.
if command -v cygpath >/dev/null 2>&1; then
  FREEFALL_INSTALL_DIR=$(cygpath -u "$FREEFALL_INSTALL_DIR")
fi
case "$FREEFALL_INSTALL_DIR" in
  "$HOME/../"*) exit 2 ;;
  "${HOME%/*}"/*) ;;
  *) echo "fixture destination must be in the temporary test folder" >&2; exit 2 ;;
esac
DMG_NAME=Skydiving-macOS.dmg
APPIMAGE_NAME=Skydiving-linux-x86_64.AppImage
MSI_NAME=Skydiving-windows-x64.msi
SUMS_NAME=SHA256SUMS

TMP=""
MNT=""
STAGE=""

say() { printf '%s\n' "$*"; }
fail() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [ -n "$MNT" ]; then
    hdiutil detach -quiet "$MNT" >/dev/null 2>&1 || hdiutil detach -force -quiet "$MNT" >/dev/null 2>&1 || true
  fi
  if [ -n "$STAGE" ]; then rm -rf "$STAGE"; fi
  if [ -n "$TMP" ]; then rm -rf "$TMP"; fi
}

release_base() {
  case "${FREEFALL_RELEASE_URL:-}" in
    file:///*) BASE=${FREEFALL_RELEASE_URL%/} ;;
    *) fail "unrendered template: only local test fixtures are supported" ;;
  esac
}

fetch() {
  curl -q -fsS --proto '=file' -o "$2" "$1" || fail "could not download $1"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    echo "none"
  fi
}

# verify <file> <name>: the file's SHA-256 must equal the line for <name> in SHA256SUMS.
verify() {
  expected=$(awk -v n="$2" '{ f = $2; sub(/^\*/, "", f); if (f == n) { print tolower($1); exit } }' "$TMP/$SUMS_NAME")
  [ -n "$expected" ] || fail "$2 is not listed in $SUMS_NAME; nothing was installed"
  case "$expected" in
    *[!0-9a-f]*) fail "$SUMS_NAME has a malformed line for $2; nothing was installed" ;;
  esac
  [ "${#expected}" -eq 64 ] || fail "$SUMS_NAME has a malformed line for $2; nothing was installed"
  actual=$(sha256_of "$1")
  [ "$actual" != "none" ] || fail "need sha256sum or shasum to check the download; nothing was installed"
  [ "$actual" = "$expected" ] || fail "checksum mismatch for $2 (expected $expected, got $actual); nothing was installed"
  say "Checksum OK ($2)"
}

download_checked() {
  TMP=$(mktemp -d "${TMPDIR:-/tmp}/freefall-install.XXXXXX")
  say "Downloading $1"
  fetch "$BASE/$SUMS_NAME" "$TMP/$SUMS_NAME"
  fetch "$BASE/$1" "$TMP/$1"
  verify "$TMP/$1" "$1"
}

install_macos() {
  ver=$(sw_vers -productVersion 2>/dev/null || echo 0)
  major=${ver%%.*}
  [ "$major" -ge 14 ] 2>/dev/null || fail "Skydiving needs macOS 14 or newer (this Mac has $ver)."
  command -v hdiutil >/dev/null 2>&1 || fail "hdiutil not found"

  DEST=$FREEFALL_INSTALL_DIR

  download_checked "$DMG_NAME"

  MNT="$TMP/mnt"
  mkdir "$MNT"
  hdiutil attach -nobrowse -readonly -noautoopen -quiet -mountpoint "$MNT" "$TMP/$DMG_NAME" \
    || fail "could not open $DMG_NAME"
  [ -d "$MNT/Skydiving.app" ] || fail "Skydiving.app is not in $DMG_NAME"

  mkdir -p "$DEST" || fail "cannot create $DEST"
  [ -w "$DEST" ] || fail "cannot write to $DEST"
  STAGE="$DEST/.Skydiving.app.installing"
  [ ! -e "$STAGE" ] || fail "staging directory exists"
  ditto "$MNT/Skydiving.app" "$STAGE" || fail "could not copy Skydiving.app to $DEST"
  hdiutil detach -quiet "$MNT" >/dev/null 2>&1 || hdiutil detach -force -quiet "$MNT" >/dev/null 2>&1 || true
  MNT=""

  if [ -e "$DEST/Skydiving.app" ]; then
    mv "$DEST/Skydiving.app" "$TMP/previous.app" || fail "could not replace $DEST/Skydiving.app"
  fi
  mv "$STAGE" "$DEST/Skydiving.app" || fail "could not move Skydiving.app into $DEST"
  STAGE=""
  say "Installed $DEST/Skydiving.app"
}

install_linux() {
  arch=${FREEFALL_ARCH:-$(uname -m)}
  case "$arch" in
    x86_64 | amd64) ;;
    *) fail "the Linux build is for x86_64; this machine is $arch" ;;
  esac
  DEST=${FREEFALL_INSTALL_DIR:-"$HOME/.local/bin"}

  download_checked "$APPIMAGE_NAME"

  mkdir -p "$DEST" || fail "cannot create $DEST"
  chmod 755 "$TMP/$APPIMAGE_NAME"
  mv "$TMP/$APPIMAGE_NAME" "$DEST/freefall" || fail "could not write $DEST/freefall"
  say "Installed $DEST/freefall"
  case ":$PATH:" in
    *":$DEST:"*) say "Run: freefall" ;;
    *) say "Run: $DEST/freefall (or add $DEST to your PATH)" ;;
  esac
}

main() {
  trap cleanup EXIT
  trap 'exit 130' INT TERM
  command -v curl >/dev/null 2>&1 || fail "curl not found"
  release_base
  os=${FREEFALL_OS:-$(uname -s)}
  case "$os" in
    Darwin | darwin) install_macos ;;
    Linux | linux) install_linux ;;
    MINGW* | MSYS* | CYGWIN* | Windows* | windows)
      say "On Windows, download and run the installer:"
      say "  $BASE/$MSI_NAME"
      say "Check it against $BASE/$SUMS_NAME"
      ;;
    *) fail "no Skydiving build for $os" ;;
  esac
}

# Everything runs from here, so a download cut short by the network runs nothing.
main "$@"
