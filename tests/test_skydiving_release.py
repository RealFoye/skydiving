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
