"""v72: Windows full-desktop /v1/session parity, ChatGPT vision, open/tile prompts, and batch strokes."""
import asyncio
import json

import pytest

from brain_host import as_brain_host
from freefall.brain.prompt import system_prompt
from freefall.providers.fake import FakeProvider
from freefall.server import portable
from freefall.server.desktop_session import DesktopSession, run_desktop_session
from freefall.server.pen import CanvasPolicy
from freefall.server.session import HEADER
from test_protocol_spec import jpeg
from test_window_session import Pipe

DESKTOP_CREATE = dict(
    client="freefall-windows/gui",
    mode="drive",
    modes=["dry-run", "drive"],
    input_backend="win32",
    capture="screen",
    drive_consent=True,
    full_authority=True,
    confirmations=False,
    app_notes=False,
    displays=[dict(id=1, width_pt=1280, height_pt=720, scale=1.0, origin=[0, 0])],
    platform="windows",
    capabilities=["ax.query", "drag.path", "window.tile", "open.app", "draw"],
)


def test_desktop_session_allows_screen_drive_and_refuses_lanes(monkeypatch):
    as_brain_host(monkeypatch, "windows")

    async def run():
        pipe = Pipe()
        model = FakeProvider(
            script=['open "Notepad"\ntile "Notepad" left\ndone "ready"']
        )
        model.supports_images = True
        job = asyncio.create_task(run_desktop_session(lambda: model, pictures=True, pipes=pipe))
        try:
            pipe.put("session.create", DESKTOP_CREATE)
            created = await pipe.next("session.created")
            pipe.sid = created["session"]
            pipe.inbox.put_nowait(HEADER.pack(1, 0.1, 1) + jpeg())
            pipe.put("media.frame.meta", dict(seq=1, width=128, height=96, display=1, scale=0.1))
            pipe.put("input.text.append", {"text": "打开记事本并放在左边"})
            seen = []
            while True:
                ev = await asyncio.wait_for(pipe.outbox.get(), 3)
                if ev["type"] == "computer.commands":
                    for cmd in ev["data"]["cmds"]:
                        seen.append(cmd["line"])
                        pipe.put(
                            "computer.command.results",
                            {"results": [{"cmd_id": cmd["cmd_id"], "ok": True, "at": 0.2, "observed": {"via": "noop"}}]},
                        )
                elif ev["type"] == "task.updated" and ev["data"]["state"] == "done":
                    break
                elif ev["type"] == "confirm.request":
                    raise AssertionError("full_authority must not ask confirmation")
            assert seen == ['open "Notepad"', 'tile "Notepad" left', 'done "ready"']
            assert len(model.calls) == 1
            prompt_text = model.calls[0]["messages"][0].content
            assert 'open "Name"' in prompt_text
            assert 'tile ["App"] left|right|top|bottom|max|center' in prompt_text
        finally:
            pipe.inbox.put_nowait(None)
            await job

    asyncio.run(run())


def test_desktop_session_rejects_lane_tags_and_text_only_vision():
    async def run():
        pipe = Pipe()
        bad_create = dict(
            DESKTOP_CREATE,
            lane_id="1",
            lane_label="One",
            lane_color="#245AD3",
            lane_group="11111111-1111-4111-8111-111111111111",
            lane_window="1-2-3",
        )
        pipe.put("session.create", bad_create)
        await asyncio.wait_for(run_desktop_session(lambda: FakeProvider(script=[]), pictures=True, pipes=pipe), 5)
        assert pipe.closed

        from freefall.config import Config

        text_only = FakeProvider(script=[])
        text_only.supports_images = False
        s = DesktopSession(
            cfg=Config(provider="desktop-session", decider="local", data_dir="", app_notes=False, log_sessions=False),
            ws=Pipe(),
            factory=lambda: text_only,
            pictures=True,
        )
        with pytest.raises(ValueError, match="provider does not support pictures"):
            s.provider_for()
        with pytest.raises(ValueError, match="provider change refused"):
            s.provider_for("other")
        await s.close()

    asyncio.run(run())


def test_desktop_session_enables_windows_batch_pen_strokes():
    async def run():
        from freefall.config import Config

        s = DesktopSession(Config(provider="desktop-session", decider="local", data_dir="", app_notes=False),
                           Pipe(), factory=lambda: None, pictures=True)
        try:
            await s.create(DESKTOP_CREATE)
            assert s.swift_strokes is True
            assert s.full_authority is True
            assert s.confirmations is False
            assert s.mode == "drive"
            assert s.capture_mode == "screen"
        finally:
            await s.close()

    asyncio.run(run())


def test_portable_factory_passes_text_only_to_chatgpt(monkeypatch):
    seen = []

    class DummyChatGPT:
        def __init__(self, **kwargs):
            seen.append(kwargs)

    from freefall.providers import chatgpt, plan_login

    monkeypatch.setattr(chatgpt, "find_codex", lambda: "/fake/codex")
    monkeypatch.setattr(chatgpt, "ChatGPTProvider", DummyChatGPT)
    monkeypatch.setattr(plan_login, "root", lambda: type("P", (), {"__truediv__": lambda self, x: "/fake/work"})())

    setup = {"provider": "ChatGPT", "key": "", "model": ""}
    portable.factory_for(setup)()
    portable.factory_for(setup, text_only=False)()
    assert [entry["text_only"] for entry in seen] == [True, False]


def test_windows_open_and_tile_prompts_keep_legacy_app_client_unchanged():
    base = system_prompt(platform="windows")
    assert system_prompt(platform="windows", app_client=True) == base
    opened = system_prompt(platform="windows", open_app=True)
    assert 'open "Name"' in opened
    assert 'open "Notepad"' in opened
    assert "Press win to open Start" not in opened
    tiled = system_prompt(platform="windows", window_tile=True)
    assert 'tile ["App"] left|right|top|bottom|max|center' in tiled
    assert 'tile ["App"]' not in system_prompt(platform="windows", guide=True, window_tile=True)


def test_canvas_policy_recognizes_windows_paint():
    policy = CanvasPolicy("在当前画图软件画布里画一只小猪", "mspaint.exe")
    assert policy.pinned_app == "mspaint"
    assert CanvasPolicy("在当前 Paint 画布画圆", "mspaint.exe").pinned_app == "mspaint"
