"""Tests for Skydiving local v71 drawing speed and ChatGPT provider fixes."""

from __future__ import annotations

import asyncio

from freefall.act.executor import Executor
from freefall.act.quartz import DryRunBackend
from freefall.brain.loop import Brain, BrainConfig
from freefall.capture.ring import FrameRing
from freefall.clock import SessionClock
from freefall.commands import Command, LineParser, Rejected
from freefall.providers import chatgpt
from freefall.providers.base import Frame, Message, StreamTiming
from freefall.safety.gate import SafetyGate


def _frame(seq: int = 1, w: int = 1000, h: int = 650) -> Frame:
    return Frame(jpeg=b"\xff\xd8\xff\xe0\x01", width=w, height=h, t=1.0, seq=seq)


def _batch_parser(w: int = 1000, h: int = 650) -> LineParser:
    return LineParser(
        width=w,
        height=h,
        native_pen=True,
        path_drag=True,
        stroke_midpoint=True,
        batch_pen=True,
    )


def test_split_lines_preserves_penscript_indentation_and_raises_cap():
    assert chatgpt.MAX_LINES_PER_CALL == 80
    lines = chatgpt.split_lines(
        {
            "lines": [
                "  wait 10  ",
                "penscript",
                "for dx in (0, 260):  ",
                "    circle(320 + dx, 300, 60)",
                "    for ey in (-15, 15):",
                "        circle(320 + dx + ey, 290, 6)",
                "endscript",
                "  done \"ok\"  ",
            ]
        }
    )
    assert lines == [
        "wait 10",
        "penscript",
        "for dx in (0, 260):",
        "    circle(320 + dx, 300, 60)",
        "    for ey in (-15, 15):",
        "        circle(320 + dx + ey, 290, 6)",
        "endscript",
        'done "ok"',
    ]

    # Single multi-line string input behaves identically.
    block = "penscript\nfor i in range(2):\n    line(200 + i * 50, 200, 240 + i * 50, 240)\nendscript"
    assert chatgpt.split_lines({"lines": block}) == [
        "penscript",
        "for i in range(2):",
        "    line(200 + i * 50, 200, 240 + i * 50, 240)",
        "endscript",
    ]

    # More than 24 lines (old cap) are preserved up to MAX_LINES_PER_CALL (80).
    many = ["line(100, 100, 120, 120)"] * 40
    assert len(chatgpt.split_lines({"lines": many})) == 40
    assert len(chatgpt.split_lines({"lines": ["wait 1"] * 100})) == 80


def test_split_lines_with_penscript_emits_strokes_immediately_on_endscript():
    raw_lines = chatgpt.split_lines(
        {
            "lines": [
                "penscript",
                "for cx in (320, 620):",
                "    circle(cx, 320, 70)",
                "    circle(cx - 24, 305, 8)",
                "    circle(cx + 24, 305, 8)",
                "    arc(cx, 335, 22, 14, 20, 160)",
                "endscript",
            ]
        }
    )
    parser = _batch_parser()
    emitted = []
    for line in raw_lines:
        emitted.extend(parser.feed(line + "\n"))
    # Strokes are emitted immediately at endscript, before flush().
    assert len(emitted) == 8
    assert all(isinstance(c, Command) and c.verb == "drag" and c.pen_path for c in emitted)
    assert parser.flush() == []


def test_invalid_or_unterminated_penscript_emits_no_strokes():
    bad = _batch_parser()
    out = bad.feed("penscript\ncircle(400, 300, 80)\n") + bad.flush()
    assert len(out) == 1 and isinstance(out[0], Rejected)
    assert "unterminated penscript" in out[0].reason

    syntax_bad = _batch_parser()
    out2 = syntax_bad.feed("penscript\nfor i in range(2):\ncircle(400, 300, 80)\nendscript\n") + syntax_bad.flush()
    assert len(out2) == 1 and isinstance(out2[0], Rejected)


def test_brain_skips_turn_history_when_provider_opts_out():
    assert chatgpt.ChatGPTProvider.supports_turn_history is False

    def run_with(supports_history: bool):
        calls: list[list[Message]] = []

        class RecordingProvider:
            name = "fake:rec"
            supports_images = True
            supports_audio_in = False
            requires_stream_completion = False
            supports_turn_history = supports_history

            def __init__(self):
                self.timing = StreamTiming()
                self.idx = 0

            async def stream(self, messages, *, images=(), max_tokens=800):
                calls.append(list(messages))
                self.idx += 1
                yield "wait 1\n" if self.idx == 1 else 'done "ok"\n'

        ring = FrameRing()
        ring.push(_frame(seq=1))
        clock = SessionClock()
        brain = Brain(
            provider=RecordingProvider(),
            decider=None,
            ring=ring,
            executor=Executor(DryRunBackend(), clock),
            gate=SafetyGate(mode="off"),
            clock=clock,
            config=BrainConfig(dry_run=True, verify_done=False, max_turns=3),
        )
        res = asyncio.run(brain.run("测试历史记录开关"))
        assert res.status == "done"
        return calls

    no_hist_calls = run_with(False)
    assert len(no_hist_calls) == 2
    assert len(no_hist_calls[0]) == 2 and len(no_hist_calls[1]) == 2

    hist_calls = run_with(True)
    assert len(hist_calls) == 2
    assert len(hist_calls[0]) == 2 and len(hist_calls[1]) == 4


class _MemoryTransport(chatgpt.Transport):
    def __init__(self):
        self.to_codex: asyncio.Queue = asyncio.Queue()
        self.from_codex: asyncio.Queue = asyncio.Queue()
        self.sent: list[dict] = []

    async def send(self, msg):
        self.sent.append(msg)
        await self.to_codex.put(msg)

    async def recv(self):
        return await self.from_codex.get()

    async def close(self):
        await self.from_codex.put(None)


def test_chatgpt_provider_delivers_indented_penscript_and_tight_reply():
    async def go():
        t = _MemoryTransport()

        async def peer_loop():
            while True:
                msg = await t.to_codex.get()
                m, rid = msg.get("method"), msg.get("id")
                if m == "initialize":
                    await t.from_codex.put({"id": rid, "result": {}})
                elif m == "account/read":
                    await t.from_codex.put({"id": rid, "result": {"account": {"type": "chatgpt"}}})
                elif m == "mcpServerStatus/list":
                    await t.from_codex.put({"id": rid, "result": {"data": [], "nextCursor": None}})
                elif m == "thread/start":
                    await t.from_codex.put({"id": rid, "result": {"thread": {"id": "T"}}})
                elif m == "turn/start":
                    await t.from_codex.put({"id": rid, "result": {"turn": {"id": "U", "status": "inProgress"}}})
                    await t.from_codex.put(
                        {
                            "id": 7,
                            "method": "item/tool/call",
                            "params": {
                                "threadId": "T",
                                "turnId": "U",
                                "callId": "c1",
                                "tool": "freefall_commands",
                                "arguments": {
                                    "lines": [
                                        "penscript",
                                        "for dx in (0, 220):",
                                        "    circle(320 + dx, 300, 50)",
                                        "endscript",
                                    ]
                                },
                            },
                        }
                    )
                    await t.from_codex.put(
                        {"method": "turn/completed", "params": {"threadId": "T", "turn": {"id": "U", "status": "completed"}}}
                    )

        peer = asyncio.create_task(peer_loop())
        p = chatgpt.ChatGPTProvider("", argv=["codex", "app-server"], transport_factory=lambda argv, cwd: t)
        try:
            chunks = [c async for c in p.stream([Message("system", "SYS"), Message("user", "draw")], images=[_frame()])]
        finally:
            peer.cancel()
            await chatgpt.close_all()
        return chunks, t.sent

    chunks, sent = asyncio.run(go())
    assert chunks == [
        "penscript\n",
        "for dx in (0, 220):\n",
        "    circle(320 + dx, 300, 50)\n",
        "endscript\n",
    ]
    parser = _batch_parser()
    emitted = []
    for chunk in chunks:
        emitted.extend(parser.feed(chunk))
    assert len(emitted) == 2 and all(isinstance(c, Command) and c.pen_path for c in emitted)
    reply = next(m for m in sent if m.get("id") == 7)
    assert reply["result"]["contentItems"][0]["text"].endswith("end your turn immediately without reasoning.")


def test_brain_freeform_prompt_guides_direct_batch_drawing():
    captured: list[str] = []

    class CaptureProvider:
        name = "fake:cap"
        supports_images = True
        supports_audio_in = False
        requires_stream_completion = False
        supports_turn_history = False

        def __init__(self):
            self.timing = StreamTiming()

        async def stream(self, messages, *, images=(), max_tokens=800):
            captured.append(messages[0].content)
            yield 'done "ok"\n'

    ring = FrameRing()
    ring.push(_frame(seq=1))
    clock = SessionClock()
    brain = Brain(
        provider=CaptureProvider(),
        decider=None,
        ring=ring,
        executor=Executor(DryRunBackend(), clock),
        gate=SafetyGate(mode="off"),
        clock=clock,
        config=BrainConfig(dry_run=True, verify_done=False, native_pen=True, path_drag=True, stroke_midpoint=True),
    )
    asyncio.run(brain.run("打开无边记画一只小猫和一只小狗"))
    assert len(captured) == 1
    sys_text = captured[0]
    assert "无边记" in sys_text
    assert "cmd+shift+/" in sys_text
    assert "penscript" in sys_text
    assert "do not waste a turn inspecting the palette" in sys_text
    assert "under 60 lines and at most 40 strokes" in sys_text
