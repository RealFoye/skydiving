"""Rebuild the local Windows client package from the pinned v68 runtime ZIP.

Use an empty output folder. Requires llvm-objdump on PATH. No network or
installed copy is consulted. The checked-in Python service must be unchanged.
"""
import argparse
import re
import subprocess
from hashlib import sha256
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile

BASE = "593c563c56bb890b6cb7994cb5f87c6cd7b769a17d9c28adb6d80cdf73400680"
MANIFEST = "MANIFEST-SHA256.txt"
SOURCE = Path(__file__).resolve().parents[3] / "src/freefall"
VC = {"vcruntime140.dll", "vcruntime140_1.dll"}


def imports(exe):
    info = subprocess.check_output(["llvm-objdump", "-p", str(exe)], text=True)
    arm = exe.name == "Speech-arm64.exe"
    arch = "coff-arm64" if arm else "coff-x86-64"
    names = set(re.findall(r"^\s*DLL Name:\s*(\S+)", info, flags=re.M | re.I))
    if f"file format {arch}" not in info or not names:
        raise ValueError(f"Unrecognized PE or wrong architecture: {exe.name}")
    names = {n.lower() for n in names}
    for name in names:
        if name.startswith(("libunwind", "libgcc", "libwinpthread", "vcruntime", "msvcp", "msvcr")):
            if arm or name not in VC:
                raise ValueError(f"Unsupported runtime for {exe.name}: {name}")
    return names & VC


def stage_runtime(root):
    required = set()
    for exe in sorted(root.glob("*.exe")):
        required.update(imports(exe))
    if "vcruntime140_1.dll" in required:
        required.add("vcruntime140.dll")
    for name in sorted(required):
        # Only from the pinned x64 embedded runtime. Never search the host.
        (root / name).write_bytes((root / "brain" / name).read_bytes())
    return required


def guide(data):
    text = data.decode("utf-8-sig").replace("\r\n", "\n")
    start = text.index("这是 Mac")
    end = text.index("仅供本地测试")
    text = text[:start] + (
        "v69 更新 Windows 主程序，沿用 v68 内置服务和语音助手。仅限本地试用。\n"
        "请先保存工作，退出所有旧版，尤其是缩在悬浮窗里的实例。不要混用旧目录的文件。\n"
        "云平台默认勾选记住密钥。点启动服务后，密钥只保存在 Windows 凭据管理器。"
        "取消勾选只用当次输入，不会删除旧密钥。重开后密钥框留空，已保存时直接点启动服务。\n"
        "按住悬浮窗语音按钮，说「打开画图软件」再松开。终稿短暂预览后自动展开到单窗口页。"
        "需要启动新应用时核对路径或微软画图的商店包名。查看快捷键冲突请点击设置。\n"
    ) + text[end:]
    start = text.index("v68 bundles")
    end = text.index("Use Paint", start)
    text = text[:start] + (
        "v69 Windows client with the v68 planner and speech helpers. Exit all older instances first.\n"
        "Start service saves cloud keys in Windows Credential Manager by default. Uncheck for session only.\n"
        "Leave the key blank to reuse a saved key. Hold Talk on the float, say Open Paint and release.\n"
        "Review the path or Microsoft Paint package before starting a new app.\n"
    ) + text[end:]
    return text.replace("\n", "\r\n").encode("utf-8-sig")


def package(base, exe, out):
    if sha256(base.read_bytes()).hexdigest() != BASE:
        raise ValueError("Unexpected v68 runtime archive")
    root = out / "Windows"
    bundle = out / "Skydiving-Windows-local-v69.zip"
    if root.exists() or bundle.exists():
        raise FileExistsError("Choose a new output directory")
    root.mkdir(parents=True)
    with ZipFile(base) as old:
        for file in old.namelist():
            name = file.removeprefix("Windows/")
            if name == MANIFEST or name.lower() in VC:
                continue
            dest = root / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            data = exe.read_bytes() if name == "Skydiving.exe" else old.read(file)
            dest.write_bytes(guide(data) if name == "使用说明.txt" else data)
    installed = root / "brain/Lib/site-packages/freefall"
    for folder in [SOURCE, installed]:
        for path in folder.rglob("*.py"):
            relative = path.relative_to(folder)
            if (SOURCE / relative).read_bytes() != (installed / relative).read_bytes():
                raise ValueError(f"Runtime needs a new service build: {relative}")
    required = stage_runtime(root)
    hashes = {
        f.relative_to(root).as_posix(): sha256(f.read_bytes()).hexdigest()
        for f in sorted(root.rglob("*")) if f.is_file()
    }
    manifest = "".join(f"{value}  {name}\n" for name, value in hashes.items()).encode()
    (root / MANIFEST).write_bytes(manifest)
    hashes[MANIFEST] = sha256(manifest).hexdigest()
    with ZipFile(bundle, "x", compression=ZIP_DEFLATED, compresslevel=3) as z:
        for name in hashes:
            z.write(root / name, "Windows/" + name)
    with ZipFile(bundle) as z:
        if len(z.namelist()) != len(hashes) or any(
            sha256(z.read("Windows/" + name)).hexdigest() != value for name, value in hashes.items()
        ):
            raise ValueError("Archive verification failed")
    print("VC runtime at root:", sorted(required), "files including manifest:", len(hashes))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ("base", "exe", "out"):
        parser.add_argument(arg, type=Path)
    args = parser.parse_args()
    package(args.base, args.exe, args.out)
