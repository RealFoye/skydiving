"""GUI sign-in. The only output is a status code. Codex owns browser callbacks and credentials."""
import asyncio
import hashlib
import os
import platform
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

VERSION = "0.175.0"
# Release archive hashes, never inferred from the download response.
ARCHIVES = {
    "x86_64-pc-windows-msvc.exe": "3f598ed819977dcb4dfa03892623519f99a4a5d8e281ab66c9ceeba933fc5d5c",
    "aarch64-apple-darwin": "256570f8e2078e860bf28b03edd0f4494f30423a7ac87dfd6c4ea1263b263c3d",
    "x86_64-apple-darwin": "35674209c472b04fb458ca4d02f46652b29de25d537cd7eea3cf21b8031e3356",
}
WINDOWS_SHA = "69d0b85808aac67e80670ac1ef90f608957f8fb0460ecbb3c88c16d100c39403"


def target():
    if sys.platform == "win32":
        return "x86_64-pc-windows-msvc.exe"
    if sys.platform == "darwin":
        return ("aarch64" if platform.machine() == "arm64" else "x86_64") + "-apple-darwin"
    raise ValueError("unsupported system")


def root():
    if sys.platform == "win32":
        base = Path(os.environ["LOCALAPPDATA"])
        if not base.is_absolute() or base.drive.startswith("\\\\"):
            raise ValueError
    else:
        base = Path.home() / "Library/Application Support"
    return base / "Skydiving" / "ChatGPT"


def managed():
    return root() / VERSION / ("codex.exe" if sys.platform == "win32" else "codex")


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def checked(path):
    if not path.is_file() or path.is_symlink() or path.resolve() != path.absolute():
        return False
    if sys.platform == "win32":
        # No PATH, npm wrappers or unverified executables on Windows.
        return digest(path) == WINDOWS_SHA
    from .chatgpt import trusted_executable
    return trusted_executable(path) is not None


def install(path, asset):
    import httpx
    name = "codex-" + asset
    url = f"https://github.com/openai/codex/releases/download/rust-v{VERSION}/{name}.tar.gz"
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if path.parent.resolve() != path.parent.absolute() or path.is_symlink():
        raise ValueError
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        archive, binary = Path(tmp) / "archive", Path(tmp) / path.name
        with httpx.stream("GET", url, follow_redirects=True, timeout=60) as r, archive.open("xb") as out:
            r.raise_for_status()
            if r.url.scheme != "https":
                raise ValueError
            for chunk in r.iter_bytes(256 * 1024):
                if out.tell() + len(chunk) > 150_000_000:
                    raise ValueError
                out.write(chunk)
        if digest(archive) != ARCHIVES[asset]:
            raise ValueError
        with tarfile.open(archive, "r:gz") as tar:
            item = tar.getmember(name)
            if not item.isfile() or not 0 < item.size <= 550_000_000:
                raise ValueError
            with tar.extractfile(item) as source, binary.open("xb") as out:
                while data := source.read(256 * 1024):
                    out.write(data)
        binary.chmod(0o700)
        if not checked(binary):
            raise ValueError
        os.replace(binary, path)


def browser(url):
    if not isinstance(url, str) or len(url) > 8192 or "\\" in url or any(c.isspace() for c in url):
        raise ValueError
    parts = urlsplit(url)
    if parts.scheme != "https" or parts.netloc not in ("auth.openai.com", "chatgpt.com", "auth0.openai.com"):
        raise ValueError
    if sys.platform == "win32":
        os.startfile(url)
    else:
        subprocess.run(["/usr/bin/open", url], check=True, timeout=10, stderr=subprocess.DEVNULL)


async def authorize(client, open_url=browser):
    """Accept only a matching callback followed by a fresh subscription identity."""
    if (client.account or {}).get("type") == "chatgpt":
        return True
    if client.account:
        return False  # never replace another sign-in
    result = await client.request("account/login/start", {"type": "chatgpt"})
    token = result.get("loginId")
    if result.get("type") != "chatgpt" or not isinstance(token, str) or not token:
        return False
    try:
        open_url(result["authUrl"])
        async with asyncio.timeout(240):
            while True:
                event = await client.logins.get()
                if not event:
                    return False
                if event.get("loginId") == token:
                    break
        if event.get("success") is not True:
            return False
        info = await client.request("account/read", {})
        return (info.get("account") or {}).get("type") == "chatgpt"
    except BaseException:
        if not client.closed:
            await client.request("account/login/cancel", {"loginId": token}, timeout=3)
        raise


async def main(login):
    from . import chatgpt
    exe = chatgpt.find_codex()
    if exe:
        state = chatgpt.login_status(exe)
        if state == "chatgpt":
            return 0
        if not login:
            return {"api-key": 3, "signed-out": 4}.get(state, 5)
    if not login:
        return 2
    if os.environ.get("FREEFALL_CODEX_BIN"):
        return 5  # never silently bypass an explicit administrator path
    # Use an isolated Codex profile for a fresh GUI sign-in. Do not log out
    # an existing API-key user or depend on their developer settings.
    path = managed()
    if not checked(path):
        try:
            await asyncio.to_thread(install, path, target())
        except Exception:
            return 6
    folder = root() / "work"
    folder.mkdir(mode=0o700, exist_ok=True)
    try:
        argv = await asyncio.to_thread(chatgpt.launch_argv, str(path))
        client = await chatgpt.shared_client(argv, str(folder))
        return 0 if await authorize(client) else 5
    finally:
        await chatgpt.close_all()


if __name__ == "__main__":
    try:
        if sys.argv[1:] not in (["login"], ["status"]):
            raise ValueError
        sys.exit(asyncio.run(main(sys.argv[1] == "login")))
    except Exception:
        sys.exit(5)
