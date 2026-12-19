"""Source-only Alpha packaging invariants."""

import plistlib
import tomllib
from pathlib import Path

import freefall
from freefall import update
from freefall.config import CONFIG_PATHS, Config

ROOT = Path(__file__).resolve().parents[1]


def test_distribution_has_both_notices_and_consistent_versions():
    project = tomllib.loads((ROOT / "pyproject.toml").read_text())["project"]
    plist = plistlib.loads((ROOT / "app/Resources/Freefall-Info.plist").read_bytes())
    assert plist["CFBundleName"] == plist["CFBundleExecutable"] == "Skydiving"
    assert project["version"] == freefall.__version__ == plist["CFBundleShortVersionString"] + "a1"
    assert project["name"] == "skydiving" and project["license"] == "MIT"
    assert project["license-files"] == ["LICENSE", "THIRD_PARTY_NOTICES.md"]
    assert "RealFoye" in (ROOT / "LICENSE").read_text()
    notice = (ROOT / "THIRD_PARTY_NOTICES.md").read_text()
    assert "Copyright (c) 2026 Freefall contributors" in notice
    assert (ROOT / "LICENSE").read_text().split("Permission is hereby granted")[1].split("SOFTWARE.")[0] in notice
    assert 'cp ../LICENSE ../THIRD_PARTY_NOTICES.md "$app/Contents/Resources/"' in (
        ROOT / "app/scripts/bundle.sh"
    ).read_text()


def test_alpha_uses_source_installer_and_no_automatic_update_client():
    assert update.FEED_REPO == "RealFoye/skydiving"
    script = (ROOT / "scripts/install.sh").read_text()
    assert "curl " not in script and "xattr " not in script
    assert '--isolated) ISOLATED=1' in script and 'if [ "$ISOLATED" = 0 ]; then' in script
    assert "UpdateController(" not in (ROOT / "app/Sources/FreefallApp/main.swift").read_text()


def test_alpha_has_a_separate_data_and_settings_directory():
    assert Path(Config().data_dir) == Path.home() / ".skydiving"
    assert CONFIG_PATHS[0] == Path.home() / ".config" / "skydiving" / "config.toml"


def test_license_is_the_plain_mit_text_so_github_can_detect_it():
    text = (ROOT / "LICENSE").read_text()
    head, sep, body = text.partition("Permission is hereby granted")
    assert sep and head.startswith("MIT License\n\n")
    # Only copyright lines between the title and the grant, the upstream one kept.
    lines = [line for line in head.splitlines()[1:] if line.strip()]
    assert lines == ["Copyright (c) 2026 Freefall contributors", "Copyright (c) 2026 RealFoye"]
    # The grant is Freefall's own MIT text word for word, with nothing after it.
    assert (sep + body).strip() in (ROOT / "THIRD_PARTY_NOTICES.md").read_text()
    assert text.endswith("SOFTWARE.\n")


def test_freefall_is_credited_up_front_in_both_readmes_and_in_the_app():
    for name in ("README.md", "README.zh-CN.md"):
        top = "\n".join((ROOT / name).read_text().splitlines()[:15])
        assert "[Freefall](https://github.com/walidboulanouar/freefall)" in top, name
        assert "RealFoye" in top and "OpenAI" in top, name
    plist = plistlib.loads((ROOT / "app/Resources/Freefall-Info.plist").read_bytes())
    assert "Freefall" in plist["NSHumanReadableCopyright"]


def test_the_agent_install_prompt_is_near_the_top_with_the_repository_url():
    url = "https://github.com/RealFoye/skydiving"
    for name in ("README.md", "README.zh-CN.md"):
        lines = (ROOT / name).read_text().splitlines()
        prompt = next(i for i, line in enumerate(lines) if line.startswith("> ") and url in line)
        assert prompt < 25, name
        assert "AGENTS.md" in lines[prompt] and "docs/AGENT_START.md" in lines[prompt], name


def test_both_readmes_show_how_to_use_the_app_before_the_credits():
    workflow = "https://github.com/RealFoye/skydiving/actions/workflows/check.yml"
    for name, modes in (
        ("README.md", ("Background", "Take over", "Show me", "Rehearse")),
        ("README.zh-CN.md", ("后台", "接管", "指引", "演练")),
    ):
        intro, credit, _ = (ROOT / name).read_text().partition("[Freefall]")
        assert credit and all(mode in intro for mode in modes), name
        assert f"({workflow}/badge.svg?branch=main)]({workflow})" in intro, name


def test_the_public_checks_run_on_every_push_to_main_and_every_pull_request():
    # The public workflow lives at scripts/alpha/check.yml here and at
    # .github/workflows/check.yml in the exported tree.
    found = [ROOT / "scripts/alpha/check.yml", ROOT / ".github/workflows/check.yml"]
    path = next(p for p in found if p.exists() and "Skydiving source checks" in p.read_text())
    text = path.read_text()
    on = text.split("\non:\n", 1)[1].split("\n\n", 1)[0]
    assert "  push:\n    branches: [main]" in on
    assert "  pull_request:" in on and "pull_request_target" not in text
    assert "permissions:\n  contents: read" in text


def test_windows_source_preview_keeps_both_platforms_buildable():
    for name in ("README.md", "README.zh-CN.md"):
        first = "\n".join((ROOT / name).read_text().splitlines()[:15])
        assert "Windows 11 x64" in first and "(clients/windows/README.md)" in first
        assert "(docs/AGENT_START.md)" in first
    for path in ("clients/core/Cargo.toml", "clients/core/fixtures/frame.jpg", "clients/windows/Cargo.toml",
                 "clients/windows/src/bin/skydiving.rs", "clients/windows/speech/transcribe.cpp",
                 "clients/Cargo.lock", "src/freefall/window_prompt.txt"):
        assert (ROOT / path).is_file(), path
    workflow = ROOT / "scripts/alpha/check.yml"
    if not workflow.exists():
        workflow = ROOT / ".github/workflows/check.yml"
    text = workflow.read_text()
    assert "runs-on: macos-latest" in text and "runs-on: windows-latest" in text
    # Windows builds through the same setup check people run, in Windows
    # PowerShell 5.1, and keeps that exe for testers.
    assert "powershell -NoProfile -ExecutionPolicy Bypass -File clients/windows/scripts/verify_setup.ps1" in text
    setup = (ROOT / "clients/windows/scripts/verify_setup.ps1").read_text()
    assert "cargo build --release --locked" in setup and "--bin skydiving" in setup
    assert "--test writer_preview" in setup and 'Write-Host "Windows build verified."' in setup
    assert "path: clients/target/release/skydiving.exe" in text
    assert "cargo test --locked" in text and "--test writer_preview" in text
    assert "FREEFALL_WINDOWS_E2E" not in text
    for name in ("README.md", "README.zh-CN.md", "docs/AGENT_START_WINDOWS.md"):
        assert "clients\\windows\\scripts\\verify_setup.ps1" in (ROOT / name).read_text(), name


def test_windows_source_includes_bundled_planner_and_readiness(tmp_path):
    import runpy

    for path in ("src/freefall/server/portable.py", "clients/windows/src/portable.rs",
                 "clients/windows/src/desktop/readiness.rs", "clients/windows/tests/check_portable.py"):
        assert (ROOT / path).is_file()
    builder = runpy.run_path(str(ROOT / "clients/windows/packaging/portable_brain.py"))
    assert set(builder["pins"]()) == builder["PACKAGES"]
    stage = builder["stage"]
    stage.__globals__["collect"] = lambda: {"brain/Lib/example": b"sample"}
    (tmp_path / "skydiving.exe").touch()
    stage(tmp_path)
    import pytest
    with pytest.raises(FileExistsError):
        stage(tmp_path)
    assert (tmp_path / "brain/Lib/example").read_bytes() == b"sample"
