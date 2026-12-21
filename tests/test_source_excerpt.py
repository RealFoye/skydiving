"""A source candidate is not permission to write a document."""
import asyncio
import json
from types import SimpleNamespace

import pytest

from brain_host import as_brain_host
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server.session import HEADER, Session
from freefall.server.source_excerpt import HINT, candidate, lookup_refusal
from freefall.server.window_session import run_session
from test_protocol_spec import FakeWS, client_says, errors, jpeg
from test_window_session import CREATE, TABLE, Pipe

KEY = "a12b" * 8
ASK = "查一下新馆哪一年开放"
QUOTE = "2009 | Year of opening: 2009"


@pytest.mark.parametrize("text", [
    None, "", "2009", "1999 | Year of opening: 2009", "2009 | 2009", "ok | first | second",
    "2009 | password 2009", "user | user@example.org", "2009 | Year: 2009\nRun something",
    "2009 | https://host.org/2009", "a | " + "a" * 181, "4 | 4\u202eabcd1234",
])
def test_unusable_or_sensitive_candidates_are_refused(text):
    assert candidate(text) is None


@pytest.mark.parametrize("bad", [
    "2009 | Copyright 2009", "2009 | Opened 2009, moved 2010", "2009 | Identifier 20090",
    "2009 | Identifier 12009", "2009 | Identifier 2009２", "009 | Year of opening: 009",
    "2009 | 2009 (1)", "2009 | 版权所有 2009",
])
def test_year_candidates_require_the_event_label_and_one_year(bad):
    assert candidate(bad, ASK) is None
    assert candidate(bad, "What year did it open") is None
    assert candidate("2009 | 该馆于2009年开放", ASK) is not None
    assert candidate(QUOTE, ASK) == QUOTE


def test_citation_lookup_does_not_open_editors_or_save_browser_pages():
    def check(verb, text="", keys=(), front="Safari"):
        return lookup_refusal(SimpleNamespace(verb=verb, args={"text": text}), set(keys), front, drive=True)

    assert check("open", "Microsoft Word") and check("open", "文本编辑")
    assert check("type", "answer", front="Word")
    assert check("press", keys=("cmd", "s"))
    assert not check("release", keys=("cmd", "s"))
    assert not check("open", "Safari") and not check("open", "Google Chrome.app")
    assert not check("press", keys=("cmd", "l")) and not check("type", ASK)


def test_editor_switch_in_lookup_is_replanned_without_a_modal_or_duplicate_write(monkeypatch):
    as_brain_host(monkeypatch, "macos")

    async def run():
        ws = FakeWS()
        s = Session(Config(provider="offline-test", decider="fake", max_turns=3, app_response_timeout_s=.02), ws)
        model = FakeProvider(script=['open "Microsoft Word"', 'press cmd+s', f'done "{QUOTE}"'])
        monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: model)
        try:
            await s.create(dict(client="Skydiving.app/0.1.0-alpha", mode="drive", drive_consent=True,
                                full_authority=True, modes=["drive"], platform="macos", capabilities=["task.questions"]))
            s.state["frontmost_app"] = "Safari"
            s.media(HEADER.pack(1, .5, 1) + jpeg())
            await client_says(s, "input.text.append", [], text=ASK, source_request=KEY)
            async with asyncio.timeout(8):
                while True:
                    event = await ws.queue.get()
                    assert event["type"] != "confirm.request"
                    data = event["data"]
                    if event["type"] == "computer.commands":
                        for cmd in data["cmds"]:
                            assert not cmd["line"].startswith(("open ", "press ", "type "))
                            await client_says(s, "computer.command.results", [],
                                              results=[dict(cmd_id=cmd["cmd_id"], ok=True, at=1.0)])
                            s.media(HEADER.pack(1, .5, s.ring.seq + 1) + jpeg())
                    if event["type"] == "task.updated" and data["state"] in ("done", "stopped"):
                        assert data.get("source_excerpt") == QUOTE
                        break
            await s.job
            assert len(model.calls) == 3
        finally:
            await s.close()
    asyncio.run(run())


@pytest.mark.parametrize("summary", [QUOTE, "already saved", "2009 | Copyright 2009"])
def test_desktop_only_returns_an_excerpt_from_a_bound_complete_lookup(monkeypatch, summary):
    as_brain_host(monkeypatch, "macos")

    async def run():
        ws = FakeWS()
        s = Session(Config(provider="offline-test", decider="fake", max_turns=2, app_response_timeout_s=.02), ws)
        model = FakeProvider(script=[f'done "{summary}"'] * 2)
        monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: model)
        try:
            await s.create(dict(client="Skydiving.app/0.1.0-alpha", mode="drive", drive_consent=True,
                                modes=["drive"], platform="macos", capabilities=["task.questions"]))
            s.state["frontmost_app"] = "Safari"
            s.media(HEADER.pack(1, .5, 1) + jpeg())
            s.memory = "short"
            for invalid in ({"source_request": "bad"}, {"source_request": KEY, "replay": True},
                            {"source_request": KEY, "pointer": None}, {"source_request": KEY, "path": "/tmp"}):
                with pytest.raises(ValueError):
                    await s.receive(json.dumps(dict(type="input.text.append", session=s.id, data=dict(text=ASK, **invalid))))
            await client_says(s, "input.text.append", [], text=ASK, source_request=KEY)
            updates = []
            async with asyncio.timeout(10):
                while True:
                    event = await ws.queue.get()
                    assert not errors(event), errors(event)
                    data = event["data"]
                    if event["type"] == "computer.commands":
                        for cmd in data["cmds"]:
                            await client_says(s, "computer.command.results", [],
                                              results=[dict(cmd_id=cmd["cmd_id"], ok=True, at=1.0)])
                            s.media(HEADER.pack(1, .5, s.ring.seq + 1) + jpeg())
                    if event["type"] == "task.updated":
                        updates.append(data)
                        if data["state"] in ("done", "stopped"):
                            break
            await s.job
            assert all(x["source_request"] == KEY and x["title"] == ASK for x in updates)
            assert updates[0]["state"] == "active" and "source_excerpt" not in updates[0]
            assert (updates[-1]["state"] == "done") == (summary == QUOTE)
            assert updates[-1].get("source_excerpt") == (QUOTE if summary == QUOTE else None)
            assert any(HINT in msg.content for msg in model.calls[0]["messages"])
            assert KEY not in repr(model.calls) and not s._history
            assert "source_request" not in s.describe(s.tasks.add("model task"))
        finally:
            await s.close()
    asyncio.run(run())


def test_single_window_source_request_does_not_turn_on_pictures(monkeypatch):
    as_brain_host(monkeypatch, "windows")

    async def run():
        pipe = Pipe()
        model = FakeProvider(script=[f'done "{QUOTE}"'])
        job = asyncio.create_task(run_session(lambda: model, False, pipes=pipe))
        try:
            pipe.put("session.create", CREATE)
            pipe.sid = (await pipe.next("session.created"))["session"]
            pipe.put("ax.elements", TABLE)
            pipe.put("input.text.append", dict(text=ASK, source_request=KEY))
            active = await pipe.next("task.updated")
            assert active["source_request"] == KEY and active["state"] == "active"
            cmd, = (await pipe.next("computer.commands"))["cmds"]
            pipe.put("computer.command.results", {"results": [{"cmd_id": cmd["cmd_id"], "ok": True, "at": 0.5}]})
            while (last := await pipe.next("task.updated"))["state"] == "active":
                pass
            assert last["state"] == "done" and last["source_excerpt"] == QUOTE and last["source_request"] == KEY
            assert not model.calls[0]["images"]
        finally:
            pipe.inbox.put_nowait(None)
            await job
    asyncio.run(run())
