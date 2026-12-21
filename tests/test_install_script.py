"""Offline packaging checks for future release artifacts.

Runs the real script against a fake release folder (file:// URL) with a good
hash, a bad hash and a missing entry. A bad or missing hash must fail and
install nothing. No network, no sudo, nothing outside tmp_path."""

import hashlib
import os
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "tests" / "fixtures" / "installer" / "check.sh"

IS_MAC = sys.platform == "darwin" and shutil.which("hdiutil") is not None
DMG = "Skydiving-macOS.dmg"
APPIMAGE = "Skydiving-linux-x86_64.AppImage"


@pytest.mark.skipif(shutil.which("sh") is None, reason="requires a POSIX shell")
@pytest.mark.parametrize("scenario", [
    "new", "old-venv", "failed-check", "wrong-tag", "zero-tests", "failed-tests",
    "missing-baseline", "missing-requests", "missing-client", "missing-app",
    "signed", "wrong-revision", "wrong-signer", "adhoc-reference", "missing-reference",
    "signer-changed", "failed-registration", "failed-signed-tests", "different-requirement",
    "signed-rebuild", "failed-render",
])
def test_local_mac_build_never_reuses_the_active_checkout(tmp_path, scenario):
    """Only the wrapper is real. All platform commands and build steps are local stubs."""
    root = tmp_path / "space in name"
    tag = "428A4C5F-768B-4F28-A33A-53DEBB626741"

    def script(name: str, body: str):
        target = root / name
        target.parent.mkdir(exist_ok=True, parents=True)
        target.write_text("#!/bin/sh\nset -eu\n" + body + "\n", encoding="utf-8", newline="\n")
        target.chmod(0o755)

    script("bin/uname", "echo Darwin")
    script("bin/uuidgen", f"echo {tag}")
    reported_id = "wrong" if scenario == "wrong-tag" else "$SKYDIVING_LOCAL_BUILD_ID"
    reported_rev = "6" if scenario == "wrong-revision" else "$SKYDIVING_LOCAL_VERSION"
    script("bin/plutil", f"""
test "$1" = "-extract"
case "$6" in
  *skydiving-local-earlier/*) echo 71.2; exit 0 ;;
  *skydiving-local-previous-major/*) echo 70.9; exit 0 ;;
esac
case "$2" in
  SkydivingLocalBuildID) echo "{reported_id}" ;;
  CFBundleVersion) echo "{reported_rev}" ;;
  *) exit 1 ;;
esac
""")
    signed = scenario in {"signed", "signed-rebuild", "failed-render", "wrong-signer", "adhoc-reference", "signer-changed",
                          "failed-registration", "failed-signed-tests", "different-requirement"}
    cert = "a" * 40
    if signed:
        (tmp_path / "skydiving/app/build/skydiving-37e/Skydiving.app").mkdir(parents=True)
    if scenario == "signed-rebuild":
        for build in ("earlier", "previous-major"):
            previous = root / f"app/build/skydiving-local-{build}/Skydiving.app/Contents/Info.plist"
            previous.parent.mkdir(parents=True)
            previous.touch()
    if scenario in {"signer-changed", "missing-reference"}:
        (root / ".venv").mkdir()
        (root / ".venv/.skydiving-local-checkout").touch()
        (root / ".venv/.skydiving-local-signer").write_text("b" * 40)
    requirement = f'identifier "dev.realfoye.skydiving" and certificate leaf = H"{cert}"'
    original = "cdhash invalid" if scenario == "adhoc-reference" else requirement
    built = "cdhash changed" if scenario == "different-requirement" else requirement
    script("bin/codesign", f"""
if [ "$1" = -dr ]; then
    case "$3" in
      *skydiving-37e/*) echo 'designated => {original}' >&2 ;;
      *) echo 'designated => {built}' >&2 ;;
    esac
elif [ "$1" = --verify ] && [ "$#" -gt 3 ]; then
    test "$3" = '-R={requirement}'
    test "{scenario}" != wrong-signer
    echo verified > verified
fi
""")
    script("bin/swift", """
test "$1" = -
test "$2" = "$PWD/app/build/$FREEFALL_BUILD_NAME/Skydiving.app"
test -f verified
test -f renderer
cat > registration
grep -q LSRegisterURL registration
grep -q urlForApplication registration
""" + ("exit 1" if scenario == "failed-registration" else ""))
    script("bin/py", f"""
if [ "$#" = 3 ]; then
    test "$*" = "-I -B -"
    cat >/dev/null
else
    test "$4" = "$PWD/app/build/$FREEFALL_BUILD_NAME/Skydiving.app"
    test -f verified
    cat > renderer
    grep -q -- '--render-onboarding' renderer
    test "{scenario}" != failed-render
fi
""")
    script("scripts/install.sh", 'test "$*" = "--isolated --brain"\nmkdir -p .venv/bin\ncp bin/py .venv/bin/python')
    bundle = 'test "$FREEFALL_BUILD_NAME" = "skydiving-local-$SKYDIVING_LOCAL_BUILD_ID"\n'
    if scenario == "signed-rebuild":
        bundle += 'test "$SKYDIVING_LOCAL_VERSION" = 71.3\n'
    if signed:
        bundle += f'test "$FREEFALL_SIGN_ID" = "{cert}"\ntest "$FREEFALL_SIGN_TIMESTAMP" = none\n'
    script("app/scripts/bundle.sh", bundle)
    checks = """
test "$1" = "--filter"
test "$3" = "--no-parallel"
for expected in LocalBaselineTests QuestionTests FullAuthoritySessionTests DesktopSessionTests GuideRequestTests ProtocolSpecTests \\
    typedAndSpokenSearchesGoStraightToTheAgent fullAuthorityIsAnInformedIdleOptInAndSendsMessagesWithoutAClick \\
    aFreshInstallSendsDictationWithoutAClick theReviewSettingHoldsDictationUntilConfirmed \\
    documentsRunWithoutAClickButMessagesAndRehearsalWait; do
  case "$2" in *"$expected"*) ;; *) exit 2 ;; esac
done
"""
    for name, marker in [
        ("baseline", "SKYDIVING_LOCAL_BASELINE_RAN"),
        ("requests", "SKYDIVING_LOCAL_GUIDE_REQUESTS_RAN"),
        ("client", "SKYDIVING_LOCAL_GUIDE_CLIENT_RAN"),
        ("app", "SKYDIVING_LOCAL_GUIDE_APP_RAN"),
    ]:
        if scenario not in {"zero-tests", f"missing-{name}"}:
            checks += f"echo {marker}\n"
    if scenario in {"failed-tests", "failed-signed-tests"}:
        checks += "exit 1\n"
    script("app/scripts/test.sh", checks)
    script("scripts/check.sh", "exit 1" if scenario == "failed-check" else 'test -n "$FREEFALL_BUILD_NAME"')
    shutil.copyfile(ROOT / "scripts" / "build-local-mac.sh", root / "scripts" / "build-local-mac.sh")
    if scenario == "old-venv":
        (root / ".venv").mkdir()
    active = root / "Library/Application Support/Skydiving/brain.json"
    active.parent.mkdir(parents=True)
    active.write_bytes(b"old")
    result = subprocess.run(
        ["sh", "-c", 'unset FREEFALL_SIGN_ID; export PATH="$PWD/bin:$PATH" HOME="$PWD"; sh scripts/build-local-mac.sh'],
        cwd=root, capture_output=True, timeout=20,
    )
    success = scenario in {"new", "signed", "signed-rebuild"}
    assert (result.returncode == 0) == success, result.stderr
    assert (root / "registration").exists() == (scenario in {"signed", "signed-rebuild", "failed-registration"})
    assert (root / "renderer").exists() == (scenario in {"signed", "signed-rebuild", "failed-registration", "failed-render"})
    if scenario in {"signed", "signed-rebuild"}:
        assert (root / ".venv/.skydiving-local-signer").read_text().strip() == cert
    assert active.read_bytes() == b"old"
    assert (root / ".venv" / f".skydiving-local-{tag}").exists() == success
    if scenario == "old-venv":
        assert not list((root / ".venv").iterdir())


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def write_sums(release: Path, entries: dict[str, str]) -> None:
    (release / "SHA256SUMS").write_text("".join(f"{h}  {n}\n" for n, h in entries.items()), encoding="utf-8")


def run(tmp_path: Path, release: Path, dest: Path, **extra: str) -> subprocess.CompletedProcess:
    tmpdir = tmp_path / "t"
    tmpdir.mkdir(exist_ok=True)
    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin:/usr/sbin:/sbin"),
        "HOME": str(tmp_path / "home"),
        "TMPDIR": str(tmpdir),
        "FREEFALL_RELEASE_URL": release.as_uri(),
        "FREEFALL_INSTALL_DIR": str(dest),
        "FREEFALL_NO_OPEN": "1",
        **extra,
    }
    return subprocess.run(["sh", str(SCRIPT)], env=env, capture_output=True, text=True, timeout=120)


def leftovers(tmp_path: Path) -> list[Path]:
    return list((tmp_path / "t").iterdir())


def mounted(tmp_path: Path) -> bool:
    """Is anything still mounted under the script's temp folder? (Checks mount
    points, not `hdiutil info`: macOS may attach a new DMG on its own to scan it.)"""
    table = subprocess.run(["mount"], capture_output=True, text=True).stdout
    t = tmp_path / "t"
    return str(t) in table or str(t.resolve()) in table


@pytest.fixture
def mac_release(tmp_path):
    """A release folder with a real DMG holding a tiny Skydiving.app."""
    if not IS_MAC:
        pytest.skip("needs macOS hdiutil")
    src = tmp_path / "dmgroot"
    app = src / "Skydiving.app" / "Contents"
    (app / "MacOS").mkdir(parents=True)
    (app / "Info.plist").write_bytes(
        plistlib.dumps(
            {"CFBundleIdentifier": "test.freefall.fake", "CFBundleExecutable": "Skydiving", "CFBundleVersion": "9.9"}
        )
    )
    exe = app / "MacOS" / "Skydiving"
    exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    exe.chmod(0o755)
    release = tmp_path / "release"
    release.mkdir()
    subprocess.run(
        [
            "hdiutil",
            "create",
            "-quiet",
            "-srcfolder",
            str(src),
            "-volname",
            "Skydiving",
            "-format",
            "UDZO",
            "-ov",
            str(release / DMG),
        ],
        check=True,
        timeout=120,
    )
    yield release
    detach_images_under(tmp_path)


def detach_images_under(root: Path) -> None:
    """macOS sometimes attaches a freshly made DMG by itself (no mount point)
    to scan it. Detach any image of ours so the test leaves nothing behind."""
    out = subprocess.run(["hdiutil", "info", "-plist"], capture_output=True, timeout=30).stdout
    try:
        images = plistlib.loads(out).get("images", [])
    except Exception:
        return
    prefixes = (str(root), str(root.resolve()))
    for image in images:
        if str(image.get("image-path", "")).startswith(prefixes):
            devs = [e["dev-entry"] for e in image.get("system-entities", []) if "dev-entry" in e]
            if devs:
                subprocess.run(
                    ["hdiutil", "detach", "-force", "-quiet", min(devs, key=len)], capture_output=True, timeout=30
                )


@pytest.fixture
def linux_release(tmp_path):
    release = tmp_path / "release"
    release.mkdir()
    (release / APPIMAGE).write_bytes(b"\x7fELF fake appimage\n")
    return release


def test_shellcheck_clean():
    sc = shutil.which("shellcheck")
    if not sc:
        pytest.skip("shellcheck not installed")
    r = subprocess.run([sc, "-s", "sh", str(SCRIPT)], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr


def test_script_runs_only_from_its_last_line():
    """A download cut short must run nothing: all work happens in main, called last."""
    lines = [ln for ln in SCRIPT.read_text(encoding="utf-8").splitlines() if ln.strip() and not ln.startswith("#")]
    assert lines[-1] == 'main "$@"'
    assert not [ln for ln in lines if "sudo" in ln.split("#")[0]]


def test_good_hash_installs_the_app(tmp_path, mac_release):
    write_sums(mac_release, {DMG: sha256(mac_release / DMG)})
    dest = tmp_path / "Apps"
    r = run(tmp_path, mac_release, dest)
    assert r.returncode == 0, r.stdout + r.stderr
    plist = dest / "Skydiving.app" / "Contents" / "Info.plist"
    assert plistlib.loads(plist.read_bytes())["CFBundleVersion"] == "9.9"
    assert os.access(dest / "Skydiving.app" / "Contents" / "MacOS" / "Skydiving", os.X_OK)
    assert "Checksum OK" in r.stdout
    assert not (dest / ".Skydiving.app.installing").exists()
    assert not mounted(tmp_path) and not leftovers(tmp_path)


def test_good_hash_replaces_an_older_install(tmp_path, mac_release):
    write_sums(mac_release, {DMG: sha256(mac_release / DMG).upper()})  # case of the hex does not matter
    dest = tmp_path / "Apps"
    (dest / "Skydiving.app" / "old").mkdir(parents=True)
    r = run(tmp_path, mac_release, dest)
    assert r.returncode == 0, r.stdout + r.stderr
    assert not (dest / "Skydiving.app" / "old").exists()
    assert (dest / "Skydiving.app" / "Contents" / "Info.plist").exists()


@pytest.mark.parametrize("sums", ["bad", "missing", "malformed"])
def test_bad_or_missing_hash_installs_nothing(tmp_path, mac_release, sums):
    good = sha256(mac_release / DMG)
    if sums == "bad":
        write_sums(mac_release, {DMG: good[:-1] + ("0" if good[-1] != "0" else "1")})
    elif sums == "missing":
        write_sums(mac_release, {"Skydiving-other.dmg": good})
    else:
        write_sums(mac_release, {DMG: good[:40]})
    dest = tmp_path / "Apps"
    r = run(tmp_path, mac_release, dest)
    assert r.returncode != 0
    assert "nothing was installed" in r.stderr
    assert not dest.exists() or not any(dest.iterdir())
    assert not mounted(tmp_path) and not leftovers(tmp_path)


def test_bad_hash_keeps_the_existing_install(tmp_path, mac_release):
    write_sums(mac_release, {DMG: "0" * 64})
    dest = tmp_path / "Apps"
    keep = dest / "Skydiving.app" / "keep"
    keep.mkdir(parents=True)
    r = run(tmp_path, mac_release, dest)
    assert r.returncode != 0 and "checksum mismatch" in r.stderr
    assert keep.exists() and sorted(p.name for p in dest.iterdir()) == ["Skydiving.app"]


def test_missing_release_fails(tmp_path):
    release = tmp_path / "empty"
    release.mkdir()
    dest = tmp_path / "Apps"
    r = run(tmp_path, release, dest, FREEFALL_OS="Linux", FREEFALL_ARCH="x86_64")
    assert r.returncode != 0 and "could not download" in r.stderr
    assert not dest.exists()


def test_linux_good_hash_installs_the_appimage(tmp_path, linux_release):
    write_sums(linux_release, {APPIMAGE: sha256(linux_release / APPIMAGE)})
    dest = tmp_path / "bin"
    r = run(tmp_path, linux_release, dest, FREEFALL_OS="Linux", FREEFALL_ARCH="x86_64")
    assert r.returncode == 0, r.stdout + r.stderr
    installed = dest / "freefall"
    assert installed.read_bytes() == (linux_release / APPIMAGE).read_bytes()
    assert os.access(installed, os.X_OK)
    assert not leftovers(tmp_path)


def test_linux_bad_hash_installs_nothing(tmp_path, linux_release):
    write_sums(linux_release, {APPIMAGE: "f" * 64})
    dest = tmp_path / "bin"
    r = run(tmp_path, linux_release, dest, FREEFALL_OS="Linux", FREEFALL_ARCH="x86_64")
    assert r.returncode != 0 and "checksum mismatch" in r.stderr
    assert not (dest / "freefall").exists() and not leftovers(tmp_path)


def test_linux_other_arch_is_refused(tmp_path, linux_release):
    r = run(tmp_path, linux_release, tmp_path / "bin", FREEFALL_OS="Linux", FREEFALL_ARCH="aarch64")
    assert r.returncode != 0 and "x86_64" in r.stderr


def test_windows_prints_the_msi_link(tmp_path, linux_release):
    r = run(tmp_path, linux_release, tmp_path / "x", FREEFALL_OS="MINGW64_NT-10.0")
    assert r.returncode == 0
    assert linux_release.as_uri() + "/Skydiving-windows-x64.msi" in r.stdout
    assert not (tmp_path / "x").exists()


def test_unrendered_template_refuses_to_guess_a_repo(tmp_path):
    if "{{REPO_SLUG}}" not in SCRIPT.read_text(encoding="utf-8"):
        pytest.skip("rendered copy")
    env = {"PATH": os.environ.get("PATH", ""), "HOME": str(tmp_path), "FREEFALL_OS": "Linux"}
    r = subprocess.run(["sh", str(SCRIPT)], env=env, capture_output=True, text=True, timeout=30)
    assert r.returncode != 0 and "unrendered template" in r.stderr
