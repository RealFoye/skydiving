"""Native CI smoke check. Never request sign-in, open a browser or start a turn."""
import asyncio
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "src"))
from freefall.providers import chatgpt, plan_login


async def probe():
    path = plan_login.managed()
    assert plan_login.checked(path) and chatgpt.find_codex() == str(path)
    assert await plan_login.main(False) == 4
    argv = chatgpt.launch_argv(str(path))
    try:
        client = await chatgpt.shared_client(argv, str(path.parent))
        assert client.account is None
        print("Native Codex initialized with an empty account and restricted tools.")
    finally:
        await chatgpt.close_all()


def check():
    if os.environ.get("GITHUB_ACTIONS") != "true" or sys.platform != "win32":
        raise RuntimeError("Use a clean Windows Actions runner.")
    with tempfile.TemporaryDirectory(dir=Path.cwd()) as folder:
        os.environ["LOCALAPPDATA"] = folder
        path = plan_login.managed()
        path.parent.mkdir(parents=True)
        asset = plan_login.target()
        name = "codex-" + asset
        archive = Path(folder) / "release.tar.gz"
        url = f"https://github.com/openai/codex/releases/download/rust-v{plan_login.VERSION}/{name}.tar.gz"
        subprocess.run(["curl.exe", "--fail", "-sSL", "--retry", "2", "-o", str(archive), url], check=True)
        if plan_login.digest(archive) != plan_login.ARCHIVES[asset]:
            raise ValueError("Unexpected Codex archive")
        with tarfile.open(archive) as tar, path.open("xb") as out:
            with tar.extractfile(name) as stream:
                while data := stream.read(256 * 1024):
                    out.write(data)
        asyncio.run(probe())


if __name__ == "__main__":
    check()
