"""Collect a Windows runtime, hashed wheels and the shared Python package."""
import argparse
import hashlib
import re
import tarfile
import zipfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[3]
CACHE = ROOT / ".tools/win16"
RUNTIME = "cpython-3.12.16+20261124-x86_64-pc-windows-msvc-install_only_stripped.tar.gz"
DIGEST = "96694b50dcfde13d56e40346ddaa552a9cd650290e9b933cecf83c1d82226960"
PACKAGES = frozenset("pillow websockets click httpx httpcore h11 anyio certifi idna typing-extensions python-socks msgpack".split())


def pins():
    lock = (ROOT / "scripts/brain-lock.txt").read_text(encoding="utf-8")
    groups = re.split("(?=^[a-z0-9-]+==)", lock, flags=re.M)
    result = {g.partition("==")[0]: g for g in groups if g.partition("==")[0] in PACKAGES}
    if result.keys() != PACKAGES:
        raise ValueError("Missing dependency lock")
    return result


def collect():
    result = {}
    def add(name, data):
        p = PurePosixPath(name)
        if p.is_absolute() or ".." in p.parts or ":" in name or "\\" in name or name in result:
            raise ValueError("Unsafe or duplicate entry")
        result[name] = data

    archive = CACHE / "python.tar.gz"
    if hashlib.sha256(archive.read_bytes()).hexdigest() != DIGEST:
        raise ValueError("Wrong CPython runtime")
    with tarfile.open(archive) as tar:
        for f in tar:
            if f.isdir():
                continue
            if not f.isfile() or not f.name.startswith("python/"):
                raise ValueError(f.name)
            path = f.name.removeprefix("python/")
            if path.endswith(".pyc") or "/__pycache__/" in path:
                continue
            if path.startswith(("Lib/venv/", "DLLs/_test", "DLLs/_ctypes_test.", "DLLs/_tkinter.", "Lib/site-packages/", "Lib/ensurepip/", "Lib/test/", "Lib/idlelib/",
                                "Lib/tkinter/", "Scripts/", "include/", "libs/", "tcl/")) or path == "pythonw.exe":
                continue
            add("brain/" + path, tar.extractfile(f).read())
    lib = "brain/Lib/site-packages/"
    expected = pins()
    for wheel in sorted((CACHE / "wheels").glob("*.whl")):
        package = wheel.name.split("-", 1)[0].replace("_", "-").lower()
        digest = hashlib.sha256(wheel.read_bytes()).hexdigest()
        if "--hash=sha256:" + digest not in expected.pop(package, ""):
            raise ValueError("Unexpected wheel " + wheel.name)
        with zipfile.ZipFile(wheel) as z:
            for name in z.namelist():
                if name.endswith("/"):
                    continue
                if ".data/" in name or name.endswith(".pth"):
                    raise ValueError(name)
                add(lib + name, z.read(name))
    if expected:
        raise ValueError("Missing wheels")
    source = ROOT / "src/freefall"
    for path in sorted(source.rglob("*")):
        if path.suffix == ".py" or path.name in ("tested_models.json", "update_keys.json", "window_prompt.txt"):
            if path.resolve() != path:
                raise ValueError(path)
            add(lib + "freefall/" + path.relative_to(source).as_posix(), path.read_bytes())
    add("brain/SOURCES.txt", (RUNTIME + "\n" + DIGEST + "\n" + "".join(pins().values())).encode())
    return result


def stage(directory):
    """Create a new brain folder. Never merge with an existing installation."""
    root = directory.resolve()
    if not root.is_dir() or not (root / "skydiving.exe").is_file():
        raise ValueError("Select the build directory containing skydiving.exe")
    target = root / "brain"
    if target.exists() or target.is_symlink():
        raise FileExistsError("Choose a build directory without a brain directory")
    contents = collect()
    target.mkdir()
    for name, data in contents.items():
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("xb") as out:
            out.write(data)
    print("Staged", len(contents), "files alongside skydiving.exe")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stage", type=Path, help="add a new brain folder beside a built skydiving.exe")
    parser.add_argument("--pins", type=Path, help="create a new pip requirements file")
    args = parser.parse_args()
    if args.stage:
        stage(args.stage)
    elif args.pins:
        with args.pins.open("x", encoding="utf-8") as out:
            out.write("".join(pins().values()))
    else:
        print("".join(pins().values()), end="")
