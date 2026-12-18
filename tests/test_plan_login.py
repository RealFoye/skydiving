"""Synthetic account replies only. No browser, system account or paid turn."""
import asyncio
import io
import json
import tarfile

import pytest

from freefall.providers import chatgpt, plan_login
from freefall.server import portable


class Client:
    account = None
    closed = False

    def __init__(self, kind="chatgpt", success=True):
        self.calls = []
        self.kind = kind
        self.logins = asyncio.Queue()
        self.logins.put_nowait({"loginId": "other", "success": not success})
        self.logins.put_nowait({"loginId": "ours", "success": success})

    async def request(self, name, args, **kwargs):
        self.calls.append(name)
        if name == "account/login/start":
            assert args == {"type": "chatgpt"}
            return {"type": "chatgpt", "loginId": "ours", "authUrl": "https://auth.openai.com/test"}
        if name == "account/login/cancel":
            assert args == {"loginId": "ours"}
            return {}
        assert name == "account/read"
        return {"account": {"type": self.kind}}


@pytest.mark.parametrize("success,kind,ok", [(True, "chatgpt", True), (False, "chatgpt", False), (True, "apiKey", False)])
def test_callback_needs_exact_id_success_and_fresh_plan(success, kind, ok):
    seen = []
    c = Client(kind, success)
    assert asyncio.run(plan_login.authorize(c, seen.append)) is ok
    assert seen == ["https://auth.openai.com/test"]
    assert ("account/read" in c.calls) == success


def test_does_not_replace_api_key_or_continue_after_failed_browser():
    c = Client()
    c.account = {"type": "apiKey"}
    assert not asyncio.run(plan_login.authorize(c, pytest.fail))
    assert c.calls == []
    c.account = None
    with pytest.raises(OSError):
        asyncio.run(plan_login.authorize(c, lambda _: (_ for _ in ()).throw(OSError())))
    assert c.calls == ["account/login/start", "account/login/cancel"]


@pytest.mark.parametrize("url", ["file:///tmp/other", "http://chatgpt.com", "https://chatgpt.com.evil.test/",
                                 "https://chatgpt.com@example.com", "https://auth.openai.com\\@example.org"])
def test_untrusted_authorization_url_never_opens(url):
    with pytest.raises(ValueError):
        plan_login.browser(url)


def test_gui_download_verifies_digest_before_install(tmp_path, monkeypatch):
    import httpx
    path = tmp_path / "component"
    name = "x86_64-pc-windows-msvc.exe"
    stream = io.BytesIO()
    with tarfile.open(fileobj=stream, mode="w:gz") as tar:
        entry = tarfile.TarInfo("codex-" + name)
        entry.size = 6
        tar.addfile(entry, io.BytesIO(b"sample"))
    class Download:
        url = httpx.URL("https://example.org/")
        def raise_for_status(self): pass
        def __enter__(self): return self
        def __exit__(self, *args): pass
        def iter_bytes(self, size): yield stream.getvalue()

    monkeypatch.setattr(httpx, "stream", lambda *a, **kw: Download())
    with pytest.raises(ValueError):
        plan_login.install(path, name)
    assert not path.exists()
    monkeypatch.setitem(plan_login.ARCHIVES, name, plan_login.hashlib.sha256(stream.getvalue()).hexdigest())
    monkeypatch.setattr(plan_login, "checked", lambda p: p.read_bytes() == b"sample")
    plan_login.install(path, name)
    assert path.read_bytes() == b"sample"


def test_portable_subscription_planner_never_gets_desktop_tools(monkeypatch, tmp_path):
    monkeypatch.setattr(chatgpt, "find_codex", lambda: "mock")
    monkeypatch.setattr(plan_login, "root", lambda: tmp_path)
    config = {"provider": "ChatGPT", "key": "", "model": ""}
    model = portable.factory_for(config)()
    assert model.text_only and model._thread_params("x")["dynamicTools"] == []
    assert model.supports_images and model.codex_bin == "mock"
    for extra in ({"key": "other"}, {"model": "other"}):
        with pytest.raises(ValueError):
            portable.factory_for({**config, **extra})


def test_writer_only_requests_body_after_handshake(monkeypatch):
    config = {"provider": "ChatGPT", "key": "", "model": ""}
    monkeypatch.setattr(portable, "read_frame", lambda limit: json.dumps(config))
    class Fake:
        async def stream(self, messages):
            assert messages[-1].content == "hello"
            yield "正文"
    monkeypatch.setattr(portable, "factory_for", lambda setup: Fake)
    results = []
    class Pipes:
        async def recv(self):
            if len(results) > 1:
                raise EOFError
            return '{"id":1,"instruction":"hello"}'
        async def send(self, raw):
            results.append(json.loads(raw))
    with pytest.raises(EOFError):
        asyncio.run(portable.write_documents(Pipes()))
    assert results == [{"id": 0, "result": {"Ok": "writer-v1"}}, {"id": 1, "result": {"Ok": "正文"}}]



def test_native_subscription_smoke_check_is_wired_to_windows():
    from pathlib import Path
    root = Path(__file__).resolve().parents[1]
    workflow = root / "scripts/alpha/check.yml"
    if not workflow.exists():
        workflow = root / ".github/workflows/check.yml"
    import re
    refs = re.findall(r"uses: actions/setup-python@(\S+)", workflow.read_text())
    assert len(refs) == 2 and refs[0] == refs[1] and re.fullmatch("[0-9a-f]{40}", refs[0])
    assert "python -I -B clients/windows/tests/check_subscription.py" in workflow.read_text().split("  windows:")[-1]
    assert (root / "clients/windows/tests/check_subscription.py").is_file()
