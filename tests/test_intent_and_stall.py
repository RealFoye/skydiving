"""Tests for v22 shared safety keywords, visual stall guard, and intent-level MCP act_intent."""

from __future__ import annotations

import asyncio
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest

from freefall.act.executor import Executor
from freefall.act.quartz import DryRunBackend
from freefall.brain.loop import Brain, BrainConfig
from freefall.capture.ring import FrameRing
from freefall.clock import SessionClock
from freefall.config import Config
from freefall.decide.fake import FakeDecider
from freefall.decide.local import risky
from freefall.mcp import build as build_mcp
from freefall.providers.fake import FakeProvider
from freefall.safety.gate import SafetyGate
from freefall.server.session import Session
from freefall.types import Frame


async def approve_stall_fixture(cmd, verdict):
    return cmd.verb == "click" and verdict.reason == "visual pointer action"


def test_chinese_high_risk_keywords_match_windows_policy_without_false_positives():
    for label in ("群发通知", "清空聊天记录", "立即清空", "注销账号", "卸载程序", "格式化磁盘", "账户充值", "退出登录", "推送消息"):
        assert risky(label), label
    for benign in ("搜索结果", "清空搜索", "清空筛选", "显示详情", "复制文本", "切换标签页"):
        assert not risky(benign), benign


def test_visual_stall_guard_stops_oscillating_actions_when_screen_never_changes(monkeypatch):
    import brain_host

    brain_host.as_brain_host(monkeypatch, "macos")
    clock = SessionClock()
    ring = FrameRing(4)
    ring.push(Frame(b"\xff\xd8same", 640, 400, clock.now()))
    scripts = [
        "click 100 100\n",
        "click 104 102\n",
        "click 98 101\n",
        "click 110 105\n",
    ]
    provider = FakeProvider(script=scripts)
    decider = FakeDecider({"risk": 0, "step_done": 0.1})
    gate = SafetyGate(decider, live=True, confirm=approve_stall_fixture, confirmations=True, platform="macos")
    brain = Brain(
        provider=provider,
        decider=decider,
        ring=ring,
        executor=Executor(DryRunBackend(), clock),
        gate=gate,
        clock=clock,
        config=BrainConfig(
            dry_run=False,
            max_turns=6,
            app_response_timeout_s=0.01,
            early_done_threshold=None,
            max_unchanged_turns=3,
        ),
        printer=lambda _: None,
    )
    result = asyncio.run(brain.run("click the stubborn button"))
    assert result.status == "stuck"
    assert result.turns == 3
    assert "3 consecutive acting turns" in (result.error or "")
    # Warned before the 3rd turn
    assert "did not change after your last 2 acting turns" in provider.calls[2]["messages"][-1].content


def test_visual_stall_guard_resets_when_screen_changes(monkeypatch):
    import brain_host

    brain_host.as_brain_host(monkeypatch, "macos")
    clock = SessionClock()
    ring = FrameRing(4)
    ring.push(Frame(b"\xff\xd8frame0", 640, 400, clock.now()))
    scripts = [
        "click 100 100\n",
        "click 104 102\n",
        "click 108 104\n",
        'done "finished"\n',
    ]
    provider = FakeProvider(script=scripts)
    decider = FakeDecider({"risk": 0, "step_done": 0.9})
    gate = SafetyGate(decider, live=True, confirm=approve_stall_fixture, confirmations=True, platform="macos")
    executor = Executor(DryRunBackend(), clock)
    orig_exec = executor.execute
    counter = [0]

    async def advancing_execute(cmd, frame):
        res = await orig_exec(cmd, frame)
        counter[0] += 1
        if counter[0] == 2:
            ring.push(Frame(b"\xff\xd8frame-changed", 640, 400, clock.now(), changed=True))
        return res

    executor.execute = advancing_execute
    brain = Brain(
        provider=provider,
        decider=decider,
        ring=ring,
        executor=executor,
        gate=gate,
        clock=clock,
        config=BrainConfig(
            dry_run=False,
            max_turns=5,
            app_response_timeout_s=0.01,
            early_done_threshold=None,
            max_unchanged_turns=3,
        ),
        printer=lambda _: None,
    )
    result = asyncio.run(brain.run("progress after second click"))
    assert result.status == "done" and result.turns == 4


def test_act_intent_verifies_local_text_and_change_without_model_roundtrip():
    async def run():
        s = Session(Config(decider="fake"))
        s.ws = SimpleNamespace()  # non-local session with mocked client request
        s.local = False
        s.modes = {"dry-run", "background"}
        s.mode = "background"
        s.target_app = "Practice"
        s.emit = AsyncMock()
        s.ring.push(Frame(b"\xff\xd8f1", 800, 600, s.clock.now()), seq=1)

        async def fake_request(key, kind, timeout, **data):
            if kind == "computer.commands":
                # Simulate app updating screen and AX table after command
                s.ring.push(Frame(b"\xff\xd8f2", 800, 600, s.clock.now() + 0.01, changed=True), seq=2)
                s.elements.receive(
                    {
                        "table": "t1",
                        "frame_seq": 2,
                        "frame": [800, 600],
                        "elements": [
                            {"n": 1, "role": "AXStaticText", "title": "已查看结果 春游", "x": 10, "y": 10, "w": 80, "h": 20}
                        ],
                    }
                )
                return {"ok": True, "at": s.clock.now()}
            return None

        s.request = fake_request
        try:
            out = await s.call("act_intent", lines=["scroll 400 300 0 -100"], expect_text="已查看结果", timeout_s=0.5)
            assert out["changed"] is True
            assert out["verified"] is True
            assert "已查看结果" in (out["matched"] or "")
        finally:
            await s.close()

    asyncio.run(run())


def test_act_intent_fails_closed_on_denied_action_and_validates_inputs():
    async def run():
        s = Session(Config(decider="fake"))
        s.capture = SimpleNamespace(stop=Mock())
        s.emit = AsyncMock()
        s.modes = {"dry-run", "background"}
        s.mode = "background"
        s.ring.push(Frame(b"\xff\xd8f1", 800, 600, s.clock.now()), seq=1)
        try:
            with pytest.raises(ValueError, match="1 to 16"):
                await s.call("act_intent", lines=[])
            out = await s.call("act_intent", lines=['type "rm -rf /"'], wait_change=True, timeout_s=0.2)
            assert out["verified"] is False
            assert out["reason"] == "action_failed"
        finally:
            await s.close()

    asyncio.run(run())


def test_mcp_freefall_act_supports_classic_and_intent_modes():
    class FakeBridge:
        def __init__(self):
            self.calls = []

        async def call(self, op, **args):
            self.calls.append((op, args))
            if op == "act":
                return ["scroll 10 10 0 -50 (ok)"]
            return {"results": ["scroll 10 10 0 -50 (ok)"], "changed": True, "verified": True, "matched": None}

        async def close(self):
            pass

    bridge = FakeBridge()
    mcp = build_mcp(bridge=bridge)
    names = {t.name for t in asyncio.run(mcp.list_tools())}
    assert len(names) == 9 and "freefall_act" in names
    asyncio.run(mcp.call_tool("freefall_act", {"lines": ["scroll 10 10 0 -50"]}))
    assert bridge.calls[0][0] == "act"
    asyncio.run(
        mcp.call_tool("freefall_act", {"lines": ["scroll 10 10 0 -50"], "expect_text": "完成", "wait_change": True, "timeout_s": 1.0})
    )
    assert bridge.calls[1][0] == "act_intent"
    assert bridge.calls[1][1]["expect_text"] == "完成"


def test_settle_does_not_rewait_stale_dispatch_on_non_mutating_turns(monkeypatch):
    import brain_host

    brain_host.as_brain_host(monkeypatch, "macos")
    clock = SessionClock()
    ring = FrameRing(4)
    ring.push(Frame(b"\xff\xd8same", 640, 400, clock.now()))
    provider = FakeProvider(script=["click 100 100\n", "not a valid command line\n", "still prose only\n"])
    decider = FakeDecider({"risk": 0, "step_done": 0.1})
    gate = SafetyGate(decider, live=True, confirm=approve_stall_fixture, confirmations=True, platform="macos")
    brain = Brain(
        provider=provider,
        decider=decider,
        ring=ring,
        executor=Executor(DryRunBackend(), clock),
        gate=gate,
        clock=clock,
        config=BrainConfig(
            dry_run=False,
            max_turns=3,
            app_response_timeout_s=0.01,
            early_done_threshold=None,
            max_unchanged_turns=None,
        ),
        printer=lambda _: None,
    )
    in_settle = False
    settle_waits = 0
    orig_wait = ring.wait_change_after
    orig_settle = brain._settle

    async def counting_wait(t, timeout):
        nonlocal settle_waits
        if in_settle:
            settle_waits += 1
        return await orig_wait(t, timeout)

    async def wrapped_settle():
        nonlocal in_settle
        in_settle = True
        try:
            await orig_settle()
        finally:
            in_settle = False

    ring.wait_change_after = counting_wait
    brain._settle = wrapped_settle
    result = asyncio.run(brain.run("settle once"))
    assert result.status == "max_turns" and result.turns == 3
    assert settle_waits == 1


def test_stall_guard_resets_when_screen_moves_during_wait_turn_and_covers_native_pen(monkeypatch):
    import brain_host

    brain_host.as_brain_host(monkeypatch, "macos")
    clock = SessionClock()
    ring = FrameRing(8)
    ring.push(Frame(b"\xff\xd8same", 640, 400, clock.now()))

    # Turns 1-2 click with no change (_unchanged_turns == 2).
    # Turn 3 waits while the window finishes loading (changed frame arrives -> resets counter to 0).
    # Turn 4 clicks with no change (_unchanged_turns == 1, must NOT trigger stuck), then turn 5 finishes.
    scripts = [
        "click 100 100\n",
        "click 104 102\n",
        "wait 0.01\n",
        "click 200 200\n",
        'done "loaded and clicked"\n',
    ]
    provider = FakeProvider(script=scripts)
    decider = FakeDecider({"risk": 0, "step_done": 0.9})
    gate = SafetyGate(decider, live=True, confirm=approve_stall_fixture, confirmations=True, platform="macos")
    executor = Executor(DryRunBackend(), clock)
    orig_exec = executor.execute

    async def exec_with_load_during_wait(cmd, frame):
        out = await orig_exec(cmd, frame)
        if cmd.verb == "wait":
            ring.push(Frame(b"\xff\xd8loaded", 640, 400, clock.now() + 0.01, changed=True), seq=2)
        return out

    executor.execute = exec_with_load_during_wait
    brain = Brain(
        provider=provider,
        decider=decider,
        ring=ring,
        executor=executor,
        gate=gate,
        clock=clock,
        config=BrainConfig(
            dry_run=False,
            max_turns=8,
            app_response_timeout_s=0.01,
            early_done_threshold=None,
            max_unchanged_turns=3,
        ),
        printer=lambda _: None,
    )
    res = asyncio.run(brain.run("wait for window then click"))
    assert res.status == "done" and res.turns == 5

    # Native pen drawing must also be protected by max_unchanged_turns (bounded at >=5 turns to allow setup steps).
    ring2 = FrameRing(4)
    ring2.push(Frame(b"\xff\xd8blank", 640, 400, clock.now()))
    pen_brain = Brain(
        provider=FakeProvider(
            script=[
                "click 100 100\n",
                "click 110 110\n",
                "click 120 120\n",
                "click 130 130\n",
                "click 140 140\n",
                "click 150 150\n",
            ]
        ),
        decider=FakeDecider({"risk": 0, "step_done": 0.1}),
        ring=ring2,
        executor=Executor(DryRunBackend(), clock),
        gate=SafetyGate(FakeDecider({"risk": 0, "step_done": 0.1}), live=True, confirm=approve_stall_fixture, confirmations=True, platform="macos"),
        clock=clock,
        config=BrainConfig(
            dry_run=False,
            native_pen=True,
            max_turns=10,
            app_response_timeout_s=0.01,
            early_done_threshold=None,
            max_unchanged_turns=3,
        ),
        printer=lambda _: None,
    )
    pen_res = asyncio.run(pen_brain.run("draw on canvas"))
    assert pen_res.status == "stuck" and pen_res.turns == 5


def test_act_intent_rejects_preexisting_text_when_screen_did_not_change():
    async def run():
        s = Session(Config(decider="fake"))
        s.ws = SimpleNamespace()
        s.local = False
        s.modes = {"dry-run", "background"}
        s.mode = "background"
        s.target_app = "Practice"
        s.emit = AsyncMock()
        s.ring.push(Frame(b"\xff\xd8f1", 800, 600, s.clock.now()), seq=1)
        # Pre-existing text is already on screen BEFORE the action runs.
        s.elements.receive(
            {
                "table": "t1",
                "frame_seq": 1,
                "frame": [800, 600],
                "elements": [{"n": 1, "role": "AXStaticText", "title": "已完成", "x": 10, "y": 10, "w": 60, "h": 20}],
            }
        )

        async def fake_request(key, kind, timeout, **data):
            if kind == "computer.commands":
                return {"ok": True, "at": s.clock.now()}  # no screen change!
            return None

        s.request = fake_request
        try:
            out = await s.call("act_intent", lines=["scroll 400 300 0 -100"], expect_text="已完成", timeout_s=0.15)
            assert out["changed"] is False
            assert out["verified"] is False
        finally:
            await s.close()

    asyncio.run(run())
