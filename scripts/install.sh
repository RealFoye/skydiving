#!/bin/sh
# From a fresh clone to a working Skydiving.app in one command.
#
#   scripts/install.sh            Python brain in .venv + Skydiving.app (release build)
#   scripts/install.sh --debug    faster debug build of the app
#   scripts/install.sh --brain    only the Python brain (no Swift build)
#   scripts/install.sh --open     open Skydiving.app when done
#
# Needs macOS 14+, the Command Line Tools (Swift 6) and Python 3.11+ (or uv,
# which fetches Python for you). Installs pinned dependencies only, into
# .venv inside this folder. Writes one small file that tells the app where
# its brain lives: ~/Library/Application Support/Skydiving/brain.json.
# Nothing is installed system-wide and no key is asked for here.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

ISOLATED=0
MINIMAL=0
APP_BUILD=1
OPEN=0
for arg in "$@"; do
  case "$arg" in
    --debug) FREEFALL_CONFIG=debug; export FREEFALL_CONFIG ;;
    --brain) APP_BUILD=0 ;;
    --isolated) ISOLATED=1 ;;
    --minimal) MINIMAL=1 ;;
    --open) OPEN=1 ;;
    -h|--help) sed -n '2,13p' "$0"; echo "    --isolated  skip the per-user service configuration"; echo "    --minimal   omit optional ONNX speech packages"; exit 0 ;;
    *) echo "unknown option: $arg (see --help)"; exit 2 ;;
  esac
done

step() { printf '\n==> %s\n' "$1"; }
fail() { printf '\nerror: %s\n' "$1" >&2; exit 1; }
START=$(date +%s)

if [ "$ISOLATED" = 1 ] && [ "$OPEN" = 1 ]; then
  fail "--isolated cannot open a normal session. Use the isolated self-test in docs/AGENT_START.md."
fi
[ "$(uname -s)" = Darwin ] || fail "Skydiving runs on macOS only."
MACOS_MAJOR=$(sw_vers -productVersion | cut -d. -f1)
[ "$MACOS_MAJOR" -ge 14 ] || fail "Skydiving needs macOS 14 or newer (this Mac has $(sw_vers -productVersion))."

# ---------------------------------------------------------------- Python brain
step "Python brain (.venv)"
VENV="$ROOT/.venv"
UV="$(command -v uv || true)"
if [ -n "${SKYDIVING_PYTHON:-}" ]; then UV=""; fi
pick_python() {
  if [ -n "${SKYDIVING_PYTHON:-}" ]; then
    "$SKYDIVING_PYTHON" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' || return 1
    echo "$SKYDIVING_PYTHON"
    return
  fi
  for name in python3.12 python3.13 python3.11 python3; do
    p="$(command -v "$name" || true)"
    [ -n "$p" ] || continue
    if "$p" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
      echo "$p"; return 0
    fi
  done
  return 1
}
if [ ! -x "$VENV/bin/python" ] || ! "$VENV/bin/python" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
  [ ! -e "$VENV" ] || fail "An incompatible .venv already exists. Keep it and build in a fresh folder."
  if [ -n "$UV" ]; then
    # On-device speech has no wheels for 3.14 yet: prefer 3.12 or 3.13 if one is here.
    "$UV" venv --quiet --no-python-downloads --python ">=3.12,<3.14" "$VENV" 2>/dev/null \
      || "$UV" venv --quiet --python ">=3.11" "$VENV"
  else
    PY="$(pick_python)" || fail "Python 3.11 or newer is missing. Install uv (https://docs.astral.sh/uv/) or Python from python.org or Homebrew (brew install python)."
    "$PY" -m venv "$VENV"
  fi
fi
echo "    $("$VENV/bin/python" --version) at $VENV"
# On-device speech (the local-stt extra, pinned in pyproject.toml) is installed
# here when this Python has its wheels (3.12 or 3.13). Nothing installs Python
# packages later: Settings > Voice only downloads the model files.
TARGET="$ROOT"
if [ "$MINIMAL" = 0 ] && "$VENV/bin/python" -c 'import sys; sys.exit(0 if (3, 12) <= sys.version_info[:2] < (3, 14) else 1)' 2>/dev/null; then
  TARGET="$ROOT[local-stt]"
fi
if [ -n "$UV" ]; then
  "$UV" pip install --quiet --python "$VENV/bin/python" -e "$TARGET"
  "$UV" pip check --python "$VENV/bin/python"
else
  "$VENV/bin/python" -m pip install --quiet --disable-pip-version-check -e "$TARGET"
  "$VENV/bin/python" -m pip check
fi
"$VENV/bin/python" -m freefall.cli --version >/dev/null || fail "the brain did not import; see the pip output above"
echo "    brain installed (pinned dependencies)"

# ---------------------------------------------------------------- Swift app
if [ "$APP_BUILD" = 1 ]; then
  step "Skydiving.app (Swift)"
  command -v swift >/dev/null 2>&1 || fail "Swift is missing. Install the Command Line Tools: xcode-select --install"
  SWIFT_VERSION=$(swift --version 2>/dev/null | sed -n 's/.*Swift version \([0-9]*\)\..*/\1/p' | head -1)
  [ "${SWIFT_VERSION:-0}" -ge 6 ] || fail "Swift 6 or newer is needed (found: $(swift --version 2>&1 | head -1)). Update the Command Line Tools."
  "$ROOT/app/scripts/bundle.sh"
fi

# Write the per-user pointer only after a successful build. Never overwrite
# the active installation during an isolated checkout check.
if [ "$ISOLATED" = 0 ]; then
  SUPPORT="$HOME/Library/Application Support/Skydiving"
  mkdir -p "$SUPPORT"
  "$VENV/bin/python" - "$VENV/bin/python" "$ROOT" "$SUPPORT/brain.json" <<'PYTHON'
import json, os, sys, tempfile
dest = sys.argv[3]
with tempfile.NamedTemporaryFile("w", dir=os.path.dirname(dest), delete=False) as fp:
    json.dump({"python": sys.argv[1], "root": sys.argv[2]}, fp, indent=2)
os.replace(fp.name, dest)
PYTHON
  echo "    recorded in $SUPPORT/brain.json"
fi
# ---------------------------------------------------------------- done
APP_PATH="$ROOT/app/build/${FREEFALL_BUILD_NAME:+$FREEFALL_BUILD_NAME/}Skydiving.app"
END=$(date +%s)
step "Ready in $((END - START)) s"
if [ "$APP_BUILD" = 1 ]; then
  echo "    built $APP_PATH"
fi
echo "    ./scripts/check.sh              verify the local build"
if [ "$APP_BUILD" = 0 ]; then echo "    use ./scripts/check.sh --brain for a service-only build"; fi
if [ "$OPEN" = 1 ] && [ "$APP_BUILD" = 1 ]; then
  open "$APP_PATH"
fi
