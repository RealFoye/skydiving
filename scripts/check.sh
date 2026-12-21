#!/bin/sh
# Static checks only. No screen capture, permission dialogs or provider calls.
set -eu
cd "$(dirname "$0")/.."
case "$*" in ""|--brain) ;; *) echo "usage: ./scripts/check.sh [--brain]" >&2; exit 2 ;; esac
.venv/bin/python - <<'PY'
import importlib.metadata as md
import pathlib, tomllib
from freefall import __version__
p = tomllib.loads(pathlib.Path("pyproject.toml").read_text())["project"]
dist = md.distribution("skydiving")
if dist.version != p["version"] or __version__ != dist.version:
    raise SystemExit("Source and installed versions differ. Re-run scripts/install.sh.")
for name in p["license-files"]:
    if not pathlib.Path(name).is_file() or not any(f.name == name for f in dist.files or []):
        raise SystemExit(f"Missing notice in source or Python package: {name}")
PY
.venv/bin/python -m freefall.cli --version
if [ "$#" = 0 ]; then
  case "${FREEFALL_BUILD_NAME:-}" in *[!A-Za-z0-9_-]*) echo "Invalid build name" >&2; exit 2 ;; esac
  app="app/build/${FREEFALL_BUILD_NAME:+$FREEFALL_BUILD_NAME/}Skydiving.app"
  codesign --verify --strict "$app"
  test -x "$app/Contents/MacOS/Skydiving"
  for name in LICENSE THIRD_PARTY_NOTICES.md; do cmp "$name" "$app/Contents/Resources/$name"; done
  for lang in en zh-Hans; do plutil -lint "$app/Contents/Resources/$lang.lproj/InfoPlist.strings"; done
fi
echo "Local installation verified."
