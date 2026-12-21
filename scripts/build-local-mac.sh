#!/bin/sh
# Side-by-side source build. Run with sh, also from a ZIP without executable bits.
set -eu
cd "$(dirname "$0")/.."
fail() { printf '%s\n' "$1" >&2; exit 1; }
[ "$(uname -s)" = Darwin ] || fail "请在 Mac 上运行 / Run on macOS."
[ "$#" = 0 ] || fail "不接收参数 / Usage: sh scripts/build-local-mac.sh"
for path in .venv app app/build app/.build; do
  [ ! -L "$path" ] || fail "请使用独立的源码文件夹 / Use a fresh checkout without linked build directories."
done
if [ -e .venv ] && [ ! -f .venv/.skydiving-local-checkout ]; then
  fail "已有其他环境，请在新文件夹解压源码 / Existing environment. Extract the sources into a fresh folder."
fi
unset PYTHONPATH PYTHONHOME VIRTUAL_ENV UV_PROJECT_ENVIRONMENT
# The public app version stays unchanged. Increase this local build number
# for each snapshot so that Launch Services can distinguish retained copies.
SKYDIVING_LOCAL_REVISION=71
# Keep rebuilds of the same revision ordered without changing the product
# version or its public update channel. Ignore unrecognised bundle versions.
rebuild=0
for info in app/build/skydiving-local-*/Skydiving.app/Contents/Info.plist; do
  [ -f "$info" ] || continue
  version=$(plutil -extract CFBundleVersion raw -o - "$info") || continue
  case "$version" in
    "$SKYDIVING_LOCAL_REVISION") old=0 ;;
    "$SKYDIVING_LOCAL_REVISION".[1-9]|"$SKYDIVING_LOCAL_REVISION".[1-9][0-9]) old=${version#*.} ;;
    *) continue ;;
  esac
  if [ "$old" -ge "$rebuild" ]; then rebuild=$((old + 1)); fi
done
[ "$rebuild" -lt 100 ] || fail "请更新本地版本号 / Increment the local revision."
SKYDIVING_LOCAL_VERSION=$SKYDIVING_LOCAL_REVISION
if [ "$rebuild" -gt 0 ]; then SKYDIVING_LOCAL_VERSION="$SKYDIVING_LOCAL_REVISION.$rebuild"; fi
export SKYDIVING_LOCAL_VERSION
reference="../skydiving/app/build/skydiving-37e/Skydiving.app"
pin=".venv/.skydiving-local-signer"
requirement=""
if [ -d "$reference" ]; then
  # Use the original app's public designated requirement, never a certificate
  # selected by display name alone. Never silently fall back to ad-hoc here.
  codesign --verify --strict "$reference" || fail "无法验证 37e 签名 / Cannot verify the 37e signature."
  requirement=$(codesign -dr - "$reference" 2>&1 | sed -n 's/^designated => //p')
  identity=$(printf '%s\n' "$requirement" | sed -nE 's/^identifier "dev\.realfoye\.skydiving" and certificate leaf = H"([0-9a-fA-F]{40})"$/\1/p')
  [ -n "$identity" ] || fail "37e 签名身份无法识别 / Unexpected signing identity for 37e."
  if [ -f "$pin" ] && [ "$(cat "$pin")" != "$identity" ]; then
    fail "37e 的签名身份已经变化 / The 37e signing identity has changed."
  fi
  [ -z "${FREEFALL_SIGN_ID:-}" ] || [ "$FREEFALL_SIGN_ID" = "$identity" ] ||
    fail "指定签名与 37e 不符 / Requested signing identity differs from 37e."
  export FREEFALL_SIGN_ID="$identity" FREEFALL_SIGN_TIMESTAMP=none
elif [ -f "$pin" ]; then
  fail "找不到原 37e，已停止以免变更签名 / Missing 37e reference. Preserving the previous signing identity."
fi
SKYDIVING_LOCAL_BUILD_ID=$(uuidgen)
case "$SKYDIVING_LOCAL_BUILD_ID" in ''|*[!A-Fa-f0-9-]*) exit 2 ;; esac
FREEFALL_BUILD_NAME="skydiving-local-$SKYDIVING_LOCAL_BUILD_ID"
export SKYDIVING_LOCAL_BUILD_ID FREEFALL_BUILD_NAME
# Install only here. Leave the per-user brain.json and existing apps alone.
sh scripts/install.sh --isolated --brain
.venv/bin/python -I -B - <<'PY'
import freefall
from pathlib import Path
from freefall.config import Config
from freefall.server.dispatch import MAX_RECOVERIES
if Path(freefall.__file__).resolve() != Path("src/freefall/__init__.py").resolve():
    raise SystemExit("服务源码目录不匹配 / The service points to a different checkout.")
# Check defaults in memory only. Do not read or write the user's settings.
cfg = Config()
if ((cfg.max_turns, cfg.drawing_turns, cfg.workflow_turns) != (60, 60, 60)
        or (cfg.max_seconds, cfg.max_tokens, MAX_RECOVERIES + 1) != (900, 4096, 10)):
    raise SystemExit("默认轮数或时限与 37e 不符 / The default task budget differs from 37e.")
PY
touch .venv/.skydiving-local-checkout
sh app/scripts/bundle.sh
app="app/build/$FREEFALL_BUILD_NAME/Skydiving.app"
test "$(plutil -extract SkydivingLocalBuildID raw -o - "$app/Contents/Info.plist")" = "$SKYDIVING_LOCAL_BUILD_ID"
test "$(plutil -extract CFBundleVersion raw -o - "$app/Contents/Info.plist")" = "$SKYDIVING_LOCAL_VERSION"
if [ -n "$requirement" ]; then
  codesign --verify --strict -R="$requirement" "$app" ||
    fail "新版未通过 37e 签名校验 / The app does not satisfy the 37e signing requirement."
  test "$(codesign -dr - "$app" 2>&1 | sed -n 's/^designated => //p')" = "$requirement" ||
    fail "新版签名要求与 37e 不同 / The designated requirements differ."
fi
sh scripts/check.sh
# Match whole suite or test names. A bare "ClientTests" also selects the
# FreefallClientTests module, including opt-in real-app and Keychain checks.
# Both XCTest and Swift Testing use a module/suite separator and may show ().
cases='BrainLaunchTests|ClientTests|CanvasIdentityTests|SourceDocumentTests|SourceDeliveryTests|TileTests'
cases="$cases|LocalBaselineTests|DesktopSessionTests|QuestionTests|FullAuthoritySessionTests|GuideRequestTests|ProtocolSpecTests"
# Keep the offline suites covered by the original module-wide match, including
# the keyboard layout, fake frame, interruption and persistent Guide checks.
cases="$cases|AXSearchTests|BackgroundSelectAllTests|CaptureStartTests|CompanionClientTests|CursorVisibilityTests"
cases="$cases|DictationReviewTests|DrawClientTests|FlightDispatchTests|FrameGateDriftTests|GuideTests"
cases="$cases|InstantClientTests|InterruptionTests|LaneOverlayTests|LaneSessionTests|MaskTests|PlanningTakeoverTests"
cases="$cases|ProcessIdentityTests|SearchHTTPTests|SpokenReplyTests|SteeringSessionTests|V22ClientTests|WritingClientTests"
cases="$cases|notInstalledSaysWhatToRun|brainThatExitsIsExplained|userRunBrainGetsNoKeys|keysSkipsMissingAndEmpty"
cases="$cases|activityLabelCountsReceivedCommandsWithoutExposingTypedText|idleWireListeningDoesNotImplyAnOpenMacMicrophone"
cases="$cases|failedKeyReplacementKeepsTheDraftForRetry|whitespaceIsNotSentToKeychain|mandarinRejectsEmptyAndMisalignedAudio"
cases="$cases|pendingPermissionAdvanceDoesNotSkipAnotherPage|revokedPermissionDoesNotAdvanceThePage|stillGrantedPermissionAdvancesOnceTheDelayFinishes"
cases="$cases|voiceClipRejectsLateChunksAndOversizeRequests|streamingClipFlushesOnceAndRejectsCallbacksAfterRelease"
cases="$cases|runSummaryOmitsRawTextEvenInImportedHistory|userStopsAreSeparateFromErrorsAndArbitraryTextIsNotSaved"
cases="$cases|aRestartedBrainStartsANewRecordForTheSameTaskID|stepsAndClocksIgnoreStaleRecordsFromHistory|olderHistoryFilesStillLoad"
cases="$cases|typedAndSpokenSearchesGoStraightToTheAgent"
cases="$cases|aFreshInstallSendsDictationWithoutAClick|theReviewSettingHoldsDictationUntilConfirmed"
cases="$cases|documentsRunWithoutAClickButMessagesAndRehearsalWait|fullAuthorityIsAnInformedIdleOptInAndSendsMessagesWithoutAClick"
cases="(^|[./])($cases)([./(]|$)"
log=".venv/.skydiving-local-$SKYDIVING_LOCAL_BUILD_ID.log"
printf '%s\n' '正在核对 37e 的设置与交互 / Checking 37e settings and interactions…'
# Keep isolated tests sequential. The speech test renders to buffers only.
unset FREEFALL_REPLY_WAV
if ! sh app/scripts/test.sh --filter "$cases" --no-parallel >"$log" 2>&1; then
  cat "$log" >&2
  fail "本地测试失败 / Local tests failed."
fi
cat "$log"
grep -Fq SKYDIVING_LOCAL_BASELINE_RAN "$log" ||
  fail "没有运行基线测试，请检查 Swift 工具链 / Baseline test did not run. Check the Swift toolchain."
# Some Apple toolchains report success when Swift Testing discovers no
# cases. Check each target before allowing this build to start its brain.
for marker in SKYDIVING_LOCAL_GUIDE_REQUESTS_RAN SKYDIVING_LOCAL_GUIDE_CLIENT_RAN SKYDIVING_LOCAL_GUIDE_APP_RAN; do
  grep -Fq "$marker" "$log" ||
    fail "未运行全部指引测试，请检查 Swift 工具链 / Missing instruction-only tests. Check the Swift toolchain."
done
# Enable this bundle only after all checks. The ID in the signed plist is
# opaque and contains no home directory or user name.
if [ -n "$requirement" ]; then
  if [ ! -f "$pin" ]; then
    (set -C; printf '%s\n' "$identity" > "$pin")
  fi
  # macOS can prefer an older, previously opened copy to a registered one.
  # Launch only the signed bundle's isolated renderer, not a normal session.
  .venv/bin/python -I -B - "$PWD/$app" <<'PY'
from pathlib import Path
import subprocess, sys, tempfile
with tempfile.TemporaryDirectory(prefix="skydiving-check-") as folder:
    subprocess.run(["/usr/bin/open", "-n", "-g", "-W", sys.argv[1],
                    "--args", "--render-onboarding", folder], check=True, timeout=120)
    for language in ("zh", "en"):
        for theme in ("light", "dark"):
            image = Path(folder, language, f"4-permissions-{theme}.png")
            if not image.is_file() or image.stat().st_size == 0:
                raise SystemExit("未能核对新版启动 / Local app launch check failed.")
print("双语引导渲染通过 / Both onboarding languages rendered.")
PY
  swift - "$PWD/$app" <<'SWIFT'
import AppKit
import CoreServices
let url = URL(fileURLWithPath: CommandLine.arguments.last!).resolvingSymlinksInPath()
let id = "dev.realfoye.skydiving"
guard Bundle(url: url)?.bundleIdentifier == id, LSRegisterURL(url as CFURL, true) == noErr else {
    print("注册新版失败 / Could not register the local app.")
    exit(1)
}
for _ in 0..<30 {
    if NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.resolvingSymlinksInPath().path == url.path {
        print("系统启动路径已核对 / Verified launch path", url.path)
        exit(0)
    }
    Thread.sleep(forTimeInterval: 0.1)
}
print("系统仍指向其他副本 / macOS still resolves another copy.",
      NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.path ?? "—")
exit(1)
SWIFT
fi
touch ".venv/.skydiving-local-$SKYDIVING_LOCAL_BUILD_ID"
printf '\n%s\n%s\n' '本地版已验证，请先退出旧版再打开 / Verified. Quit the old app before opening this one.' "$PWD/$app"
