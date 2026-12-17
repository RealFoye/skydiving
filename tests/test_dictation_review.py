"""Push-to-talk final text has one owner. No live speech service, network or input."""

import asyncio
import json

import pytest

from freefall.config import Config
from freefall.server.session import HEADER, Session
from test_protocol_spec import FakeWS, client_says, errors


@pytest.mark.parametrize("platform", ["macos", "windows"])
def test_negotiated_draft_review_never_also_starts_a_task(platform, monkeypatch):
    examples = iter(["给周末骑行群发消息说明天见", "新建一个 Word 文档，输入明天见", "", "停止。"])

    class Speech:
        async def transcribe(self, pcm, rate):
            return next(examples)

    monkeypatch.setattr("freefall.server.session.make_stt", lambda *args: Speech())

    async def run():
        ws = FakeWS()
        s = Session(Config(provider="fake", decider="fake"), ws)
        try:
            await s.create(dict(mode="dry-run", modes=["dry-run"], platform=platform, capabilities=["dictation.review"]))
            assert ws.text[0]["data"]["dictation_review"] is True
            sent = []
            for index in range(4):
                s.media(HEADER.pack(2, 0, index + 1) + b"\x00\x10\x00\xf0" * 40)
                await client_says(s, "input.audio.end", sent, dictation_id=f"clip-{index}", pointer={"x": 9, "y": 2})
                await s.transcription
            await client_says(s, "input.audio.end", sent, dictation_id="empty")
            assert all(not errors(e) for e in ws.text)
            assert not any(e["type"] in ("task.updated", "computer.commands") for e in ws.text)
            replies = [e["data"] for e in ws.text if e["type"] in ("live.transcript", "error")]
            assert [r["dictation_id"] for r in replies] == ["clip-0", "clip-1", "clip-2", "clip-3", "empty"]
            assert replies[0]["text"] == "给周末骑行群发消息说明天见" and replies[0]["final"] is True
            assert replies[1]["text"].startswith("新建") and replies[1]["role"] == "user"
            assert replies[2]["code"] == "audio" and replies[3]["stopped"] is True
            assert replies[4]["code"] == "audio_empty"
        finally:
            await s.close()

    asyncio.run(run())


@pytest.mark.parametrize("caps,data", [([], {"dictation_id": "x"}), (["dictation.review"], {}),
                                      (["dictation.review"], {"dictation_id": "bad id"})])
def test_inconsistent_review_never_falls_back_to_automatic_execution(caps, data):
    async def run():
        s = Session(Config(provider="fake", decider="fake"), FakeWS())
        try:
            await s.create(dict(mode="dry-run", modes=["dry-run"], capabilities=caps))
            s.media(HEADER.pack(2, 0, 1) + b"\x00\x10\x00\xf0" * 40)
            with pytest.raises(ValueError):
                await s.receive(json.dumps(dict(type="input.audio.end", data=data)))
            assert not s.audio and s.transcription is None
        finally:
            await s.close()

    asyncio.run(run())
