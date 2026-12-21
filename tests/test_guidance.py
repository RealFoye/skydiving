"""One-off desktop guidance. No real model, app, display, or OS input."""
import asyncio
from pathlib import Path

import pytest

from brain_host import as_brain_host
from freefall.brain.guidance import guide_request
from freefall.commands import parse_line
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server.session import HEADER, Session
from test_action_receipts import exercise, final
from test_pen_strokes import PIG, _draw
from test_protocol_spec import FakeWS, client_says, jpeg


CASES = Path(__file__).parents[1] / "protocol/guide-requests.tsv"
TASK = "只告诉我怎样在当前画布上画一棵树，不要操作"
TEACH = 'say "选中画笔，先画树干，再画树冠。"\ndone "画法已说明"'


@pytest.mark.parametrize("row", CASES.read_text(encoding="utf-8").splitlines())
def test_shared_request_examples(row):
    kind, title = row.split("\t")
    assert kind in ("guide", "pass")
    assert guide_request(title) == (kind == "guide")


@pytest.mark.parametrize("mode,platform,full", [
    ("drive", "macos", True), ("drive", "macos", False),
    ("background", "macos", True), ("background", "windows", True),
    ("background", "windows", False),
])
def test_actual_desktop_planner_teaches_without_acting(monkeypatch, mode, platform, full):
    model = FakeProvider(script='open "Safari"\nclick 12 15\ntype "x"\npress return\ndrag 4 5 10 12\n' + TEACH)
    lines, approvals, events = asyncio.run(exercise(
        monkeypatch, "教我打开浏览器，然后搜索敦煌", [model],
        mode=mode, platform=platform, full=full, question=True))
    assert len(model.calls) == 1
    assert "Guide mode" in model.calls[0]["messages"][0].content
    assert lines == TEACH.splitlines()
    assert not approvals
    assert final(events)["state"] == "done"
    assert all(event["type"] not in {"task.question", "confirm.request"} for event in events)


def test_natural_guide_never_enters_native_pen_but_limited_canvas_still_can(monkeypatch):
    async def run():
        attack = PIG.splitlines()[0] + '\ndrag 20 25 25 40\n' + TEACH
        _, strokes, reviews, state, errors = await _draw(
            monkeypatch, [attack], full_authority=True, request=TASK)
        assert not strokes and not reviews and state == "done" and not errors

        _, strokes, reviews, state, errors = await _draw(
            monkeypatch, [PIG + '\ndone "已画好"'], full_authority=True,
            request="在当前画布上画一只小猪，不要改动其他看板")
        assert strokes and not reviews and state == "done" and not errors

    asyncio.run(run())


def test_guide_sink_cannot_post_even_when_the_planner_is_bypassed(monkeypatch):
    async def run():
        as_brain_host(monkeypatch, "macos")
        s = Session(Config(provider="offline-test", decider="local", data_dir="", log_sessions=False), FakeWS())
        try:
            await s.create(dict(mode="drive", modes=["drive"], platform="macos", drive_consent=True,
                                full_authority=True, capabilities=["drag.path", "task.questions"]))
            s.media(HEADER.pack(1, 1, 1) + jpeg())
            b = s.brain(model=FakeProvider(), planning=True, guide_only=True)
            assert b.pointer is None and b.cfg.guide
            for command in ['type "hello"', "click 3 3", "press return", 'open "Safari"', "scroll 5 5 0 -1"]:
                receipt = await b.executor.execute(parse_line(command), s.ring.newest())
                assert receipt.error.startswith("guide_mode")
            assert all(e["type"] != "computer.commands" for e in s.ws.text)
        finally:
            await s.close()
    asyncio.run(run())


def test_next_explicit_request_can_act_on_the_same_connection(monkeypatch):
    async def run():
        as_brain_host(monkeypatch, "macos")
        ws = FakeWS()
        s = Session(Config(provider="offline-test", decider="local", data_dir="", app_notes=False,
                           log_sessions=False, app_response_timeout_s=.02), ws)
        await s.create(dict(mode="drive", modes=["drive"], platform="macos", drive_consent=True,
                            full_authority=True, capabilities=["drag.path"]))
        s.state["frontmost_app"] = "Fixture"
        plans = iter([FakeProvider(script=TEACH), FakeProvider(script='type "hello"\ndone "typed"')])
        monkeypatch.setattr(s, "provider_for", lambda *_: next(plans))
        s.media(HEADER.pack(1, 1.0, 1) + jpeg())
        s.guide_history = [("private guide context", "previous")]
        settings = (s.mode, s.consent, s.confirmations, s.target_app, s.capture_mode, s.cfg.max_turns)
        try:
            async with asyncio.timeout(8):
                for idx, request in enumerate((TASK, '请输入“hello”')):
                    ws.text.clear()
                    await client_says(s, "input.text.append", [], text=request)
                    assert s.job
                    while not s.job.done():
                        event = await ws.queue.get()
                        if event["type"] == "computer.commands":
                            cmd, = event["data"]["cmds"]
                            assert cmd["mode"] == "drive"
                            await client_says(s, "computer.command.results", [],
                                              results=[dict(cmd_id=cmd["cmd_id"], at=1.0, ok=True)])
                            s.media(HEADER.pack(1, 1.0, s.ring.seq + 1) + jpeg(color="blue"))
                    await s.job
                    lines = [cmd["line"] for e in ws.text if e["type"] == "computer.commands"
                             for cmd in e["data"]["cmds"]]
                    assert lines == (TEACH.splitlines() if idx == 0 else ['type "hello"', 'done "typed"'])
                    assert not any(e["type"] in {"confirm.request", "error"} for e in ws.text)
                    assert s.guide_history == [("private guide context", "previous")]
                    assert settings == (s.mode, s.consent, s.confirmations, s.target_app, s.capture_mode, s.cfg.max_turns)
        finally:
            await s.close()
    asyncio.run(run())
