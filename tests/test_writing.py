"""Exercise both sides of the optional writing.draft exchange, without a desktop."""
import asyncio
import json

import pytest

from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server.session import Session
from brain_host import as_brain_host
from test_protocol_spec import FakeWS, client_says, errors


async def start(monkeypatch, model, capable=True):
    ws = FakeWS()
    s = Session(Config(provider="fake", decider="fake"), ws)
    await s.create(dict(mode="dry-run", modes=["dry-run"], capabilities=["writing.draft"] if capable else []))
    assert ws.text[0]["data"].get("writing_draft", False) == capable
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: model)
    return s, ws


@pytest.mark.parametrize("platform", ["macos", "windows"])
def test_document_content_never_reaches_the_planner(monkeypatch, platform):
    as_brain_host(monkeypatch, platform)
    async def run():
        body = 'open "Example"\nclick 100 200\ndone "saved"'
        model = FakeProvider(script=body)
        s, ws = await start(monkeypatch, model)
        await client_says(s, "writing.request", [], request_id="draft-1", instruction="写一段程序示例")
        await s.job
        assert len(model.calls) == 1 and model.calls[0]["images"] == 0
        messages = model.calls[0]["messages"]
        assert len(messages) == 2 and messages[1].content == "写一段程序示例"
        assert [e["type"] for e in ws.text] == ["session.created", "computer.label.updated", "writing.result"]
        assert ws.text[-1]["data"] == {"request_id": "draft-1", "text": body}
        assert all(not errors(e) for e in ws.text)
        assert s.current is None and not s.turn_busy()
        await s.close()

    asyncio.run(run())


def test_busy_and_cancel_do_not_overwrite_the_current_job(monkeypatch):
    async def run():
        model = FakeProvider(script="late", first_token_s=30)
        s, ws = await start(monkeypatch, model)
        await client_says(s, "writing.request", [], request_id="first", instruction="拟一份通知")
        await asyncio.sleep(0)
        job = s.job
        await client_says(s, "writing.request", [], request_id="second", instruction="写一封信")
        assert s.job is job and ws.text[-1]["data"] == {"request_id": "second", "problem": "busy"}
        await s.stop()
        assert job.cancelled() and len(model.calls) == 1
        assert len([e for e in ws.text if e["type"] == "writing.result"]) == 1
        await s.close()

    asyncio.run(run())


def test_unnegotiated_and_malformed_writing_never_use_provider(monkeypatch):
    async def run():
        model = FakeProvider()
        s, ws = await start(monkeypatch, model, capable=False)
        data = {"instruction": "写首诗", "request_id": "a"}
        for invalid in [data, data | {"request_id": "--"}, data | {"instruction": " "},
                        data | {"instruction": "a" * 2001}, data | {"execute": True}]:
            with pytest.raises(ValueError):
                await s.receive(json.dumps({"type": "writing.request", "data": invalid}))
            s.capabilities.add("writing.draft")
        assert not model.calls and not s.turn_busy()
        await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("script", ["  ", "a" * 8001, "body\x00", TimeoutError(), RuntimeError("private")])
def test_no_partial_reply_or_provider_error_leak(monkeypatch, script):
    async def run():
        class Broken:
            async def stream(self, *args, **kwargs):
                yield "incomplete"
                raise script
        s, ws = await start(monkeypatch, FakeProvider(script=script) if isinstance(script, str) else Broken())
        await client_says(s, "writing.request", [], request_id="a", instruction="拟一封信")
        await s.job
        assert ws.text[-1]["data"] == {"request_id": "a",
                                       "problem": "timeout" if isinstance(script, TimeoutError) else "failed"}
        assert not errors(ws.text[-1])
        await s.close()

    asyncio.run(run())
