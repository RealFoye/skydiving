"""Tests for Skydiving local v70 upgrades:
- Pure-math AST sandbox (`penscript`) and parser integration;
- Task-adaptive low reasoning and provider payload/fallback behavior;
- Anthropic prompt caching and stable Brain system prompt + rolling history;
- First-class `tile` command grammar, safety, and prompt gating.
"""

from __future__ import annotations

import asyncio
import json

import httpx
import pytest

from freefall import pen_script
from freefall.act.executor import Executor
from freefall.act.quartz import DryRunBackend
from freefall.brain.loop import Brain, BrainConfig, select_thinking_mode
from freefall.brain.prompt import system_prompt
from freefall.capture.ring import FrameRing
from freefall.clock import SessionClock
from freefall.commands import NORM1000, Command, LineParser, Rejected, parse_line
from freefall.config import Config
from freefall.providers.anthropic import AnthropicProvider, build_payload as anthropic_payload
from freefall.providers.base import Frame, Message, StreamTiming
from freefall.providers.deepseek import DeepSeekProvider
from freefall.providers.gemini import GeminiProvider, low_thinking
from freefall.providers.openai_compatible import OpenAICompatibleProvider
from freefall.providers.openai_responses import OpenAIResponses
from freefall.providers.openrouter import OpenRouterProvider
from freefall.safety.gate import SafetyGate


def _frame(seq: int = 1, w: int = 1000, h: int = 650) -> Frame:
    return Frame(seq=seq, t=float(seq), jpeg=b"\xff\xd8\xff\xe0" + bytes([seq % 256]), width=w, height=h)


def _sse(events: list[dict]) -> bytes:
    return b"".join(f"data: {json.dumps(e)}\n\n".encode() for e in events)


def _collect(coro):
    async def run():
        return [chunk async for chunk in coro]

    return asyncio.run(run())


# --------------------------------------------------------------- penscript
def test_penscript_composite_figure_and_helpers():
    src = """
def wheel(cx, cy, r):
    circle(cx, cy, r)
    for k in range(4):
        a = k * pi / 2
        line(cx, cy, cx + r * cos(a), cy + r * sin(a))

wheel(300, 420, 60)
wheel(620, 420, 60)
ellipse(460, 260, 70, 50)
arc(460, 260, 35, 25, 20, 160)
bezier(300, 420, 380, 300, 500, 300, 620, 420)
rect(200, 120, 40, 20)
polygon([(400, 200), (430, 170), (460, 200)])
pts = [(x, 500 + 10 * math.sin(x / 30)) for x in range(180, 360, 15)]
stroke(pts)
"""
    strokes = pen_script.evaluate_pen_script(src, width=1000, height=650)
    assert len(strokes) == 16
    assert strokes[0][0] == strokes[0][-1]  # closed circle
    assert strokes[10][0] == strokes[10][-1]  # closed ellipse
    assert strokes[14][0] == strokes[14][-1]  # closed polygon
    assert all(2 <= len(s) <= 200 for s in strokes)
    assert all(0 <= x < 1000 and 0 <= y < 650 for s in strokes for x, y in s)


def test_penscript_resamples_long_stroke_and_rejects_excess():
    pts = pen_script.evaluate_pen_script(
        "pts = []\nfor i in range(400):\n    pts.append((100 + i, 200 + int(30 * sin(i / 20))))\nstroke(pts)",
        width=1000,
        height=650,
        max_points=200,
    )
    assert len(pts) == 1
    assert len(pts[0]) == 200
    assert pts[0][0] == (100, 200)
    assert pts[0][-1][0] == 499

    with pytest.raises(pen_script.PenScriptError):
        pen_script.evaluate_pen_script(
            "circle(500, 300, 20)\n" * 41, width=1000, height=650, max_strokes=40
        )
    with pytest.raises(pen_script.PenScriptError):
        pen_script.evaluate_pen_script("circle(50, 50, 100)", width=1000, height=650)


@pytest.mark.parametrize(
    "bad_source",
    [
        "import os\nline(1,1,2,2)",
        "from math import sin\nline(1,1,2,2)",
        "__builtins__\nline(1,1,2,2)",
        "open('x')\nline(1,1,2,2)",
        "().__class__\nline(1,1,2,2)",
        "x = 10 ** 100\nline(1,1,2,2)",
        "while True:\n    pass",
        "f = lambda x: x\nline(1,1,2,2)",
        "d = {'a': 1}\nline(1,1,2,2)",
        "a = [0] * 10000\nline(1,1,2,2)",
        "def rec():\n    return rec()\nrec()",
        "for i in range(5000):\n    pass\nline(1,1,2,2)",
        "def f():\n    return 1\nf.x",
        "def bad(x=[]):\n    return x\nline(1,1,2,2)",
    ],
)
def test_penscript_blocks_unsafe_syntax_and_budgets(bad_source):
    with pytest.raises(pen_script.PenScriptError):
        pen_script.evaluate_pen_script(bad_source, width=1000, height=650)


def test_line_parser_penscript_norm1000_single_scale_and_unterminated():
    parser = LineParser(
        width=800,
        height=600,
        space=NORM1000,
        native_pen=True,
        path_drag=True,
        stroke_midpoint=True,
        batch_pen=True,
    )
    out = parser.feed("penscript\nellipse(500, 500, 200, 200)\nendscript\n") + parser.flush()
    assert len(out) == 1 and isinstance(out[0], Command)
    assert out[0].verb == "drag" and out[0].pen_path is not None
    # Scaled once from 0-1000 grid to 800x600 frame.
    xs = [p[0] for p in out[0].pen_path]
    ys = [p[1] for p in out[0].pen_path]
    assert 235 <= min(xs) <= 245 and 555 <= max(xs) <= 565
    assert 175 <= min(ys) <= 185 and 415 <= max(ys) <= 425

    bad = LineParser(
        width=800,
        height=600,
        native_pen=True,
        path_drag=True,
        stroke_midpoint=True,
        batch_pen=True,
    )
    emitted = bad.feed("penscript\ncircle(400, 300, 80)\ndone \"nope\"\n") + bad.flush()
    assert len(emitted) == 1 and isinstance(emitted[0], Rejected)
    assert "unterminated" in emitted[0].reason

    off = LineParser(width=800, height=600, native_pen=False, batch_pen=False)
    assert all(not getattr(c, "pen_path", None) for c in off.feed("penscript\ncircle(400,300,80)\nendscript\n"))


# --------------------------------------------------------------- thinking & cache
def test_select_thinking_mode():
    assert select_thinking_mode("点击确定") is None
    assert select_thinking_mode("点击确定", native_pen=True) == "low"
    assert select_thinking_mode("用计算器计算 27 乘 13", turn=1) == "low"
    assert select_thinking_mode("用计算器计算 27 乘 13", turn=2, has_feedback=False) is None
    assert select_thinking_mode("用计算器计算 27 乘 13", turn=2, has_feedback=True) == "low"
    assert select_thinking_mode("把备忘录放到左边并排计算器", turn=1) == "low"
    assert select_thinking_mode("画一只小猪", mode="off", native_pen=True) is None
    assert select_thinking_mode("点击确定", mode="low") == "low"
    assert select_thinking_mode("画一只小猪", mode="low", guide=True, native_pen=True) is None


def test_provider_thinking_overrides_and_defaults():
    msgs = [Message("system", "sys"), Message("user", "hi")]
    ds = DeepSeekProvider("deepseek-flash", "k", "https://example.test")
    assert ds.payload(msgs, (), 1024)["thinking"] == {"type": "disabled"}
    assert ds.payload(msgs, (), 1024, thinking="low")["thinking"] == {"type": "enabled"}

    or_p = OpenRouterProvider("openrouter-test", "k", "https://example.test")
    assert or_p.payload(msgs, (), 1024)["reasoning"] == {"enabled": False}
    assert or_p.payload(msgs, (), 1024, thinking="low")["reasoning"] == {"effort": "low"}

    ol = OpenAICompatibleProvider("qwen4:35b", None, "http://127.0.0.1:11434/v1", vendor="ollama", think_off=True)
    off = ol.payload(msgs, (), 1024)
    low = ol.payload(msgs, (), 1024, thinking="low")
    assert off["reasoning_effort"] == "none" and off["think"] is False
    assert low["reasoning_effort"] == "low" and low["think"] is True

    assert low_thinking("gemini-2.5-flash") == {"thinkingBudget": 1024}
    assert low_thinking("gemini-3.5-flash") == {"thinkingLevel": "low"}
    assert low_thinking("gemini-4-live") is None


def test_anthropic_prompt_cache_and_thinking_400_fallback(monkeypatch):
    short = anthropic_payload("claude-test", [Message("system", "sys"), Message("user", "hi")], (), 512)
    assert short["system"] == "sys" and "thinking" not in short

    long_sys = "S" * 1200
    cached = anthropic_payload(
        "claude-test",
        [Message("system", long_sys), Message("user", "hi")],
        (),
        4096,
        thinking="low",
    )
    assert cached["system"] == [{"type": "text", "text": long_sys, "cache_control": {"type": "ephemeral"}}]
    assert cached["thinking"] == {"type": "enabled", "budget_tokens": 1024}

    seen: list[dict] = []

    class FakeResp:
        def __init__(self, status: int, body: bytes):
            self.status_code = status
            self.is_success = 200 <= status < 300
            self.headers = {"content-type": "text/event-stream"}
            self._body = body

        async def __aenter__(self):
            return self

        async def __aexit__(self, *args):
            return False

        async def aread(self):
            return self._body

        async def aiter_lines(self):
            for line in self._body.decode().splitlines():
                yield line

    class FakeClient:
        def stream(self, method, url, headers=None, json=None):
            seen.append(json)
            if "thinking" in json:
                return FakeResp(400, b'{"error":{"message":"unsupported thinking"}}')
            return FakeResp(
                200,
                _sse(
                    [
                        {
                            "type": "message_start",
                            "message": {
                                "usage": {
                                    "input_tokens": 50,
                                    "cache_read_input_tokens": 40,
                                    "cache_creation_input_tokens": 10,
                                }
                            },
                        },
                        {"type": "content_block_delta", "delta": {"type": "text_delta", "text": "done \"ok\"\n"}},
                        {"type": "message_delta", "usage": {"output_tokens": 3}},
                        {"type": "message_stop"},
                    ]
                ),
            )

    monkeypatch.setattr("freefall.providers._http.client", lambda base_url: FakeClient())
    p = AnthropicProvider("claude-test", "k", "https://example.test")
    out = _collect(p.stream([Message("system", long_sys), Message("user", "hi")], max_tokens=4096, thinking="low"))
    assert "".join(out) == 'done "ok"\n'
    assert len(seen) == 2 and "thinking" in seen[0] and "thinking" not in seen[1]
    assert p.timing.cache_read_tokens == 40 and p.timing.cache_creation_tokens == 10


def test_openai_responses_cache_key_and_reasoning_fallback(monkeypatch):
    seen: list[dict] = []

    class FakeResp:
        def __init__(self, status: int, body: bytes):
            self.status_code = status
            self.is_success = 200 <= status < 300
            self._body = body

        async def __aenter__(self):
            return self

        async def __aexit__(self, *args):
            return False

        async def aiter_lines(self):
            for line in self._body.decode().splitlines():
                yield line

    class FakeClient:
        def __init__(self, **kwargs):
            pass

        async def __aenter__(self):
            return self

        async def __aexit__(self, *args):
            return False

        def stream(self, method, url, headers=None, json=None):
            seen.append(json)
            if "reasoning" in json:
                return FakeResp(400, b"bad")
            return FakeResp(
                200,
                _sse(
                    [
                        {"type": "response.output_text.delta", "delta": "click 1 2\n"},
                        {
                            "type": "response.completed",
                            "response": {
                                "usage": {
                                    "input_tokens": 20,
                                    "output_tokens": 4,
                                    "input_tokens_details": {"cached_tokens": 15},
                                }
                            },
                        },
                    ]
                ),
            )

    monkeypatch.setattr(httpx, "AsyncClient", FakeClient)
    p = OpenAIResponses("gpt-6-luna", api_key="k", base_url="https://example.test/v1")
    out = _collect(p.stream([Message("user", "hi")], thinking="low", cache_key="task-key-1"))
    assert "".join(out) == "click 1 2\n"
    assert len(seen) == 2
    assert seen[0]["prompt_cache_key"] == "task-key-1" and seen[0]["reasoning"] == {"effort": "low"}
    assert "reasoning" not in seen[1] and seen[1]["prompt_cache_key"] == "task-key-1"
    assert p.timing.cache_read_tokens == 15


def test_brain_keeps_system_prompt_stable_and_appends_history():
    calls: list[tuple[list[Message], int, str | None, str | None]] = []

    class RecordingProvider:
        name = "fake:rec"
        supports_images = True
        supports_audio_in = False
        supports_thinking_override = True
        supports_cache_key = True
        requires_stream_completion = False

        def __init__(self):
            self.timing = StreamTiming()
            self.idx = 0

        async def stream(self, messages, *, images=(), max_tokens=800, thinking=None, cache_key=None):
            calls.append((list(messages), len(images), thinking, cache_key))
            self.idx += 1
            yield 'wait 1\n' if self.idx == 1 else 'done "ok"\n'

    class AlternatingElements:
        def __init__(self):
            self.calls = 0

        async def wait_for(self, seq, w, h):
            self.calls += 1
            return None

    ring = FrameRing()
    ring.push(Frame(jpeg=b"\xff\xd8\xff\xe0\x01", width=1000, height=650, t=1.0, seq=1))
    clock = SessionClock()
    brain = Brain(
        provider=RecordingProvider(),
        decider=None,
        ring=ring,
        executor=Executor(DryRunBackend(), clock),
        gate=SafetyGate(mode="off"),
        clock=clock,
        elements=AlternatingElements(),
        config=BrainConfig(dry_run=True, verify_done=False, max_turns=3, task_thinking="auto"),
    )
    res = asyncio.run(brain.run("用计算器计算 27 乘 13"))
    assert res.status == "done"
    assert len(calls) == 2
    # Turn 1 has [system, user], turn 2 has [system, user(summary), assistant(prev), user(current)].
    assert len(calls[0][0]) == 2 and len(calls[1][0]) == 4
    assert calls[0][0][0].content == calls[1][0][0].content
    assert calls[0][1] == 1 and calls[1][1] == 1
    assert calls[0][2] == "low" and calls[1][2] is None
    assert calls[0][3] and calls[0][3] == calls[1][3]


# --------------------------------------------------------------- tile
def test_tile_parse_aliases_prompt_and_guide_refusal():
    assert parse_line("tile left").args == {"position": "left"}
    assert parse_line('tile "Calculator" right').args == {"target": "Calculator", "position": "right"}
    assert parse_line('tile "Notes" maximize').args == {"target": "Notes", "position": "max"}
    assert parse_line('tile "Notes" full').raw == 'tile "Notes" max'
    assert isinstance(parse_line("tile diagonal"), Rejected)
    assert parse_line("Tile the floor nicely") is None

    assert "window.tile" not in system_prompt(platform="macos", window_tile=False)
    assert 'tile ["App"]' not in system_prompt(platform="macos", window_tile=False)
    assert 'tile ["App"] left|right|top|bottom|max|center' in system_prompt(platform="macos", window_tile=True)
    assert 'tile ["App"]' not in system_prompt(platform="macos", guide=True, window_tile=True)

    # Guide mode blocks tile.
    from freefall.commands import GUIDE_VERBS

    assert "tile" not in GUIDE_VERBS


def test_config_task_thinking_default():
    assert Config().task_thinking == "auto"
