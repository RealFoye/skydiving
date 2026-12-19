"""Offline only. Fake sessions have no network, desktop or real recipients."""
import asyncio
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from freefall.act.events import HeldState, plan_events, release_all
from freefall.act.mapping import Mapping
from freefall.brain.loop import RunResult
from freefall.brain.workflow import Step, compound, native_drawing, parse_steps, run_workflow, schedule
from freefall.commands import Command, LineParser, Rejected, parse_line
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.safety.delivery import Delivery
from freefall.safety.gate import Verdict
from freefall.server.dispatch import WireGate
from freefall.server.session import HEADER, Session
from brain_host import as_brain_host
from test_protocol_spec import FakeWS, client_says, errors, jpeg


def plan(*items):
    return [{"text": text, "kind": kind, "needs": needs} for text, kind, needs in items]


def test_only_a_complete_verbatim_graph_in_command_order():
    source = "先看总价，同时起标题，再把两者写进表格"
    good = plan(("先看总价，", "read", []), ("同时起标题，", "think", []), ("再把两者写进表格", "act", [1, 2]))
    assert compound(source) and compound("read the page, then summarize it")
    assert not compound("发消息给林林说“先吃饭，然后开会”")
    assert parse_steps(source, good)[2].needs == (1, 2)
    for change in [dict(text="把两者发给自己"), dict(kind="shell"), dict(needs=[3]),
                   dict(needs=[1, True]), dict(needs=[1]), dict(needs=[0, 1]), dict(needs=[1, 1]), dict(extra=1)]:
        assert not parse_steps(source, good[:2] + [good[2] | change])
    assert not parse_steps(source, good[:-1])
    assert not parse_steps(source, [good[0] | dict(needs=[2])] + good[1:])
    assert not parse_steps(source, good * 3)
    for a, b in [("先写信，不要", "发送"), ("先写信，", "如果可以再发送"), ("先发“开会，", "然后出发”"),
                 ("先查", "订单然后总结")]:
        assert not parse_steps(a + b, plan((a, "think", []), (b, "act", [1])))


def test_newly_ready_step_does_not_wait_for_an_unrelated_sibling():
    async def run():
        b_started, c_started = asyncio.Event(), asyncio.Event()
        states = []

        async def work(i, step, inputs):
            if i == 1:
                await b_started.wait()
            if i == 2:
                b_started.set()
                await c_started.wait()
            if i == 3:
                assert inputs == {1: "A"}
                c_started.set()
            if i == 4:
                assert inputs == {2: "B", 3: "C"}
            return RunResult("done", "ABCD"[i - 1])

        async def report(*progress):
            states.append(progress)

        steps = [Step("a", "think", ()), Step("b", "think", ()), Step("c", "think", (1,)), Step("d", "act", (2, 3))]
        result = await asyncio.wait_for(schedule(steps, work, report), 2)
        assert result.summary == "D" and states[0] == (0, 4, 2)
    asyncio.run(run())


def test_long_chain_starts_even_when_three_unrelated_leaves_would_block_all_slots():
    async def run():
        start = []
        release = asyncio.Event()

        async def work(i, step, inputs):
            start.append(i)
            if i <= 3:
                await release.wait()
            elif i == 5:
                assert inputs == {4: "4"}
            elif i == 6:
                assert inputs == {5: "5"}
                release.set()
            return RunResult("done", str(i))

        steps = [Step("independent", "think", ())] * 3 + [
            Step("collect", "read", ()), Step("transform", "think", (4,)), Step("format", "think", (5,))]
        result = await asyncio.wait_for(schedule(steps, work), 2)
        assert set(start[:3]) == {1, 2, 4} and start.index(6) < start.index(3)
        assert result.summary == "1\n2\n3\n6"
    asyncio.run(run())


def test_shared_screen_barriers_and_concurrency_limit():
    async def run():
        active = set()
        peak = 0
        timeline = []

        async def work(i, step, inputs):
            nonlocal peak
            if step.kind == "act":
                assert not active
            if step.kind == "read":
                assert 4 not in active and 5 not in active
            active.add(i)
            peak = max(peak, len(active))
            await asyncio.sleep(0)
            active.remove(i)
            timeline.append(i)
            return RunResult("done", str(i))

        steps = [Step("read", "read", ())] * 3 + [Step("act", "act", ())] * 2 + [Step("read", "read", ())]
        await schedule(steps, work)
        assert peak == 3 and timeline[3:] == [4, 5, 6]
    asyncio.run(run())


@pytest.mark.parametrize("reason", ["unverified", "stopped", "asked", "timeout", "error", "cancel"])
def test_missing_or_uncertain_result_stops_dependents_and_cancels_pending_work(reason):
    async def run():
        started, cancelled = asyncio.Event(), asyncio.Event()

        async def work(i, step, inputs):
            if i == 1:
                await started.wait()
                if reason != "cancel":
                    return RunResult(reason)
            assert i != 3, "dependent send must not run"
            try:
                started.set()
                await asyncio.Event().wait()
            finally:
                cancelled.set()

        steps = [Step("order", "think", ()), Step("other", "think", ()), Step("send", "act", (1,))]
        task = asyncio.create_task(schedule(steps, work))
        await asyncio.wait_for(started.wait(), 1)
        if reason == "cancel":
            task.cancel()
            with pytest.raises(asyncio.CancelledError):
                await task
        else:
            assert (await task).status == reason
        assert cancelled.is_set()
    asyncio.run(run())


@pytest.mark.parametrize("platform", ["macos", "windows"])
def test_real_session_routes_parallel_analysis_and_keeps_data_out_of_commands(monkeypatch, platform, capsys):
    as_brain_host(monkeypatch, platform)
    async def run():
        ws = FakeWS()
        s = Session(Config(provider="fake", decider="fake"), ws)
        await s.create(dict(mode="dry-run", modes=["dry-run"], platform=platform))
        s.media(HEADER.pack(1, 0.5, 17) + jpeg())
        s.media(HEADER.pack(1, 0.6, 18) + jpeg(color="blue"))
        items = plan(("先读标题，", "read", []), ("同时拟问候语，", "think", []), ("再把两者合并", "think", [1, 2]))
        title = "".join(item["text"] for item in items)
        values = ["click 1 2\npress return", "早上好", "早上好，今日议程"]
        providers = [FakeProvider(script=json.dumps(items))] + [
            FakeProvider(script=json.dumps(dict(ok=True, value=x))) for x in values]
        remaining = iter(providers)
        monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: next(remaining))
        monkeypatch.setattr("freefall.server.session.scripted", lambda spec: False)
        await s.start(title, user=True)
        await asyncio.wait_for(s.job, 3)
        await s.close()
        assert not [ev for ev in ws.text if ev["type"] in ("error", "computer.commands")]
        assert [ev["data"]["text"] for ev in ws.text if ev["type"] == "say"] == [values[-1]]
        assert all(not errors(ev) for ev in ws.text)
        assert [p.calls[0]["images"] for p in providers] == [0, 1, 0, 0]
        merge = json.loads(providers[-1].calls[0]["messages"][-1].content)
        assert merge["inputs"] == {"1": values[0], "2": values[1]}
        assert any(ev["data"].get("detail") == "steps:0/3/2" for ev in ws.text)
        import re
        logs = [line for line in capsys.readouterr().err.splitlines() if line.startswith("workflow ")]
        assert all(re.fullmatch(r"workflow step=[0-3] phase=[a-z_]+ ms=\d+", line) for line in logs)
        assert sorted(line.split()[2] for line in logs) == [
            "phase=plan", "phase=read", "phase=schedule", "phase=think", "phase=think", "phase=wait_initial"]
    asyncio.run(run())


@pytest.mark.parametrize("state", ["ok", "missing", "bad-plan", "stale", "changed"])
def test_action_depends_on_observed_result_no_replay_on_stale_view(state):
    async def run():
        task = SimpleNamespace(id="one", title="先查订单，再写摘要，然后读标题")
        items = plan(("先查订单，", "act", []), ("再写摘要，", "think", [1]), ("然后读标题", "read", [2]))
        if state == "bad-plan":
            items[-1]["text"] = "发送邮件"
        ring = SimpleNamespace(seq=11, wait_for=AsyncMock(return_value=state != "stale"),
                               wait_first=AsyncMock(), newest=lambda: SimpleNamespace(seq=12))
        s = SimpleNamespace(current="one", stopping=False, guard_tripped=lambda: False,
                            mode="background", ring=ring, status="Thinking", emit=AsyncMock())
        result = RunResult("done", "done" if state == "missing" else "order=230", turns=2)
        b = SimpleNamespace(_last_dispatch_t=0.01, cfg=SimpleNamespace(max_tokens=600, max_turns=5), hints=[], private_hints=[],
                            provider=FakeProvider(script=json.dumps(items)), gate=SimpleNamespace(delivery=None))

        async def execute(text):
            if state == "changed":
                s.current = "two"
            return result

        b.run = AsyncMock(side_effect=execute)
        p = FakeProvider(script=['{"ok":true,"value":"summary"}', '{"ok":true,"value":"title"}'])
        metrics = []
        final = await run_workflow(s, b, task, lambda: p, lambda: pytest.fail("replayed"),
                                   timing=lambda phase, step, ms: metrics.append((phase, step, ms)))
        phases = [phase for phase, _, _ in metrics]
        assert all(ms >= 0 for _, _, ms in metrics)
        if state == "ok":
            assert phases == ["plan", "act", "wait_update", "think", "wait_initial", "read", "schedule"]
        if state == "stale":
            assert phases == ["plan", "act", "wait_update", "schedule"]
        b.run.assert_awaited_once_with(task.title if state == "bad-plan" else items[0]["text"])
        if state == "ok":
            assert final.summary == "title"
            assert json.loads(p.calls[0]["messages"][-1].content)["inputs"] == {"1": "order=230"}
            assert ring.wait_for.await_count == 1
        elif state == "bad-plan":
            assert not p.calls and not b.private_hints
        else:
            assert not p.calls and final.status in ("stopped", "unverified")
    asyncio.run(run())


def test_native_drawing_requests():
    # Strokes themselves: test_pen_strokes.py.
    assert native_drawing("在备忘录用画笔画小猪") and native_drawing("sketch a fish in a blank canvas")
    assert not native_drawing("在备忘录画一只小猪，插入PNG")
    assert not native_drawing("发消息说“画一只小猪”")


@pytest.mark.parametrize("platform,shortcut", [("macos", "cmd+return"), ("windows", "ctrl+return")])
@pytest.mark.parametrize("automatic", [False, True])
def test_delivery_uses_policy_once_across_steps_and_apps(monkeypatch, platform, shortcut, automatic):
    as_brain_host(monkeypatch, platform)
    async def run():
        s = Session(Config(provider="fake", decider="fake"), FakeWS())
        await s.create(dict(mode="background", modes=["background"], platform=platform, confirmations=not automatic))
        s.cmd_id = "c_1"
        gate = WireGate(s, None)
        gate.confirm = AsyncMock(return_value=True)
        press = parse_line(f"press {shortcut}")
        button = Command("el_press", {"element": {"role": "AXButton", "title": "发送"}}, "press #1")
        gate.delivery = Delivery.for_request("Draft an email, do not send")
        for cmd in (button, press):
            assert (await gate.finalize(cmd, Verdict("confirm", "sends: test"))).action == "deny"
        gate.delivery = Delivery.for_request("在项目群发送消息")
        gate.delivery.in_step = False
        assert (await gate.finalize(button, Verdict("allow"))).action == "deny"
        gate.delivery.in_step = True
        gate.delivery.typed = "大家好"
        assert (await gate.check(press)).action == "allow"
        assert (await gate.finalize(button, Verdict("allow"))).action == "deny"
        assert gate.confirm.await_count == 1
        await s.close()
    asyncio.run(run())


@pytest.mark.parametrize("case", ["confirm", "automatic", "declined", "no_result", "lost_ack", "changed_body", "draft_only"])
def test_order_to_summary_to_outbox_with_simulated_client(monkeypatch, case):
    """Enter through input.text.append and answer commands in memory only."""
    as_brain_host(monkeypatch, "macos")

    async def run():
        ws = FakeWS()
        s = Session(Config(provider="offline-test", decider="fake", app_response_timeout_s=0.05), ws)
        await s.create(dict(mode="background", modes=["background"], platform="macos",
                            confirmations=case != "automatic"))
        items = plan(("先查订单，", "act", []), ("同时写问候，", "think", []),
                     ("再把两者合并，", "think", [1, 2]), ("最后把结果发给研发群", "act", [3]))
        title = "".join(item["text"] for item in items)
        order = FakeProvider(script=[json.dumps(items), 'click 10 10\ndone "订单42已出库"\n'])
        greeting = FakeProvider(script='{"ok":true,"value":"大家好"}')
        summary = FakeProvider(script='{"ok":false}' if case == "no_result" else
                               '{"ok":true,"value":"大家好，订单42已出库"}')
        message = "内容变化" if case == "changed_body" else "大家好，订单42已出库"
        send = FakeProvider(script=f'type "{message}"\npress cmd+return\ndone "消息已显示"\n')
        if case == "draft_only":
            send = FakeProvider(script=f'type "{message}"\ndone "消息已显示"\n')
        providers = iter((order, greeting, summary, send))
        monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: next(providers))
        frames = [jpeg(color="white"), jpeg(color="green")]
        history, commands, confirmations, visual, transfers = [], [], [], [], []
        s.media(HEADER.pack(1, 0.5, 1) + frames[0])
        await client_says(s, "input.text.append", history, text=title)

        async def frames_and_replies():
            number = 1
            while not s.job.done():
                await asyncio.sleep(0.01)
                number += 1
                s.media(HEADER.pack(1, number * .5, number) + frames[number % 2])
                while not ws.queue.empty():
                    event = ws.queue.get_nowait()
                    data = event["data"]
                    if event["type"] == "computer.commands":
                        for cmd in data["cmds"]:
                            line = cmd["line"]
                            commands.append(line)
                            ok = not (case == "lost_ack" and line == "press cmd+return")
                            reply = dict(cmd_id=cmd["cmd_id"], ok=ok, at=1.0)
                            if not ok:
                                reply["error"] = "no acknowledgement"
                            await client_says(s, "computer.command.results", history, results=[reply])
                    if event["type"] == "confirm.request":
                        prompt = data["summary"]
                        if prompt == "click 10 10":
                            visual.append(prompt)
                        elif prompt.startswith("type "):
                            transfers.append(prompt)
                        else:
                            confirmations.append(prompt)
                        await client_says(s, "confirm.reply", history, confirm_id=data["confirm_id"],
                                          approved=case != "declined" or prompt in visual or prompt in transfers)

        try:
            await asyncio.wait_for(asyncio.gather(s.job, frames_and_replies()), 4)
            assert visual == ["click 10 10"]
            if case == "changed_body":
                # Refused sends go back to the planner, which here retypes the
                # same wrong body until the refusal cap ends the task.
                assert transfers and set(transfers) == {f'type "{message}"'}
            else:
                assert transfers == ([] if case == "no_result" else [f'type "{message}"'])
            assert commands[0] == "click 10 10"
            assert json.loads(summary.calls[0]["messages"][-1].content)["inputs"] == {
                "1": "订单42已出库", "2": "大家好"}
            if case == "no_result":
                assert not send.calls and not confirmations
                assert commands == ["click 10 10", 'done "订单42已出库"']
            else:
                assert '"inputs": {"3": "大家好，订单42已出库"}' in send.calls[0]["messages"][-1].content
                assert len(confirmations) == int(case not in ("changed_body", "draft_only"))
                if confirmations:
                    assert "研发群" in confirmations[0] and "大家好，订单42已出库" in confirmations[0]
                assert commands.count("press cmd+return") == int(case not in ("declined", "changed_body", "draft_only"))
            failed = [ev["data"] for ev in ws.text if ev["type"] == "error"]
            assert bool(failed) == (case not in ("confirm", "automatic"))
            assert all(not errors(ev) for ev in ws.text)
        finally:
            await s.close()

    asyncio.run(run())


def test_search_return_is_not_a_send_and_recipient_search_is_not_a_body(monkeypatch):
    as_brain_host(monkeypatch, "macos")

    async def run():
        s = Session(Config(provider="fake", decider="fake"), FakeWS())
        await s.create(dict(mode="background", modes=["background"], platform="macos", confirmations=False))
        s.cmd_id = "c_1"
        gate = WireGate(s, None)
        gate.confirm = AsyncMock(return_value=True)
        gate.delivery = Delivery.for_request("在聊天应用给研发群发消息说“周五见”")
        gate.delivery.typed = "研发群"
        enter = parse_line("press return")
        verdict = await gate.assess(enter, targets=[{"role": "AXSearchField", "title": "搜索"}])
        assert (await gate.finalize(enter, verdict)).action == "allow"
        assert not gate.delivery.submitted and not gate.delivery.typed
        click = parse_line("click 12 12")
        button = [{"role": "AXButton", "title": "发送"}]
        for body in ("", "已变更", "周五见"):
            gate.delivery.typed = body
            verdict = await gate.assess(click, targets=button)
            result = await gate.finalize(click, verdict)
            assert (result.action == "allow") == (body == "周五见")
        assert gate.delivery.submitted
        assert gate.confirm.await_count == 1
        assert gate.confirm.await_args.args[0] is click
        # After the send, other work goes on; the same message again is refused.
        assert (await gate.finalize(parse_line("click 13 12"), Verdict("allow"))).action == "allow"
        gate.delivery.typed = "周五见"
        verdict = await gate.assess(click, targets=button)
        assert (await gate.finalize(click, verdict)).action == "deny"
        await s.close()

    asyncio.run(run())


def test_forward_references_and_incomplete_delivery_do_not_become_executable_steps():
    task = "先写一段致辞，再把结果发给小林"
    assert Delivery.for_request(task).requested
    assert not Delivery.for_request("只写草稿，不要发给小林").requested
    assert not parse_steps(task, plan(("先写一段致辞，", "think", []), ("再把结果发给小林", "act", [])))
    assert not parse_steps(task, plan(("先写一段致辞，", "think", []), ("再把结果发给小林", "think", [1])))
    assert parse_steps(task, plan(("先写一段致辞，", "think", []), ("再把结果发给小林", "act", [1])))


@pytest.mark.parametrize("mode,script,dragged", [
    ("drive", 'penpath 20 20 30 35 34 22\ndone "已画好"', True),
    ("drive", 'stroke 20 20 30 35 34 22\ndone "已画好"', False),
    ("background", 'penpath 20 20 30 35 34 22\ndone "仅查看"', False),
])
def test_native_drawing_is_foreground_only_and_overlay_does_not_count(monkeypatch, mode, script, dragged):
    from test_protocol_spec import drive
    as_brain_host(monkeypatch, "macos")

    async def run():
        ws = FakeWS()
        s = Session(Config(provider="offline-test", decider="fake", app_response_timeout_s=0.02), ws)
        await s.create(dict(mode=mode, drive_consent=mode == "drive", modes=[mode], platform="macos",
                            capabilities=["draw", "drag.path"]))
        model = FakeProvider(script=script)
        monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: model)
        s.media(HEADER.pack(1, 0.5, 17) + jpeg())
        ws.queue.get_nowait()
        ws.queue.get_nowait()
        try:
            await s.start("在备忘录里用画笔画一只小猪", user=True)
            await drive(s, ws, [], lambda event: event["data"].get("label") == "Listening",
                        approve=lambda d: dragged and d["summary"].startswith("画图"))
            await s.job
            lines = [c["line"] for ev in ws.text if ev["type"] == "computer.commands" for c in ev["data"]["cmds"]]
            assert ("penpath X1" in model.calls[0]["messages"][0].content) == (mode == "drive")
            if mode == "drive":
                assert "钢笔" in model.calls[0]["messages"][0].content
                assert "never redraw what is there" in model.calls[0]["messages"][0].content
            assert ("drag 20 20 30 35 34 22" in lines) == dragged
            if mode == "drive":
                failures = [ev["data"]["code"] for ev in ws.text if ev["type"] == "error"]
                assert failures == ([] if dragged else ["drawing_unavailable"])
        finally:
            await s.close()

    asyncio.run(run())



@pytest.mark.parametrize("button", ["left", "right", "middle"])
def test_wire_mouse_report_is_not_a_key_on_cleanup(monkeypatch, button):
    as_brain_host(monkeypatch, "macos")

    async def run():
        s = Session(Config(provider="fake", decider="fake"), FakeWS())
        await s.create(dict(mode="drive", drive_consent=True, modes=["drive"], platform="macos"))
        try:
            await client_says(s, "client.state", [], held=["shift", f"mouse_{button}"], pointer={"x": 10, "y": 10})
            b = s.brain()
            assert b.gate.mouse_held() and "shift" in b.gate.held_keys()
            released = b.executor.release_all()
            assert [(e.kind, e.button if e.kind == "mouse_up" else e.key)
                    for e in released] == [("mouse_up", button), ("key_up", "shift")]
            assert b.executor.release_all() == []
        finally:
            await s.close()
    asyncio.run(run())


@pytest.mark.parametrize("interrupted", ["stale_target", "gesture_interrupted", None])
def test_client_reports_mouse_down_between_moves_and_end_of_task(monkeypatch, interrupted):
    """A real client publishes mouse_left during long drags. Feed the state back
    even on a refused move so cleanup cannot obscure the original error."""
    as_brain_host(monkeypatch, "macos")

    async def run():
        ws = FakeWS()
        s = Session(Config(provider="offline-test", decider="fake", app_response_timeout_s=0.01), ws)
        await s.create(dict(mode="drive", drive_consent=True, modes=["drive"], platform="macos"))
        # A gesture written out by hand: the button stays down between lines.
        provider = FakeProvider(script='move 20 20\nhold mouse left\nmove 25 25\nmove 30 30\nmove 35 35\n'
                                       'release mouse\ndone "drawn"')
        monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: provider)
        s.media(HEADER.pack(1, 0.5, 17) + jpeg())
        sent, lines = [], []
        await s.start("在画布上手绘一只猫", user=True)
        try:
            async with asyncio.timeout(3):
                while True:
                    event = await ws.queue.get()
                    data = event["data"]
                    if event["type"] == "confirm.request":
                        assert data["summary"].startswith("hold mouse left")
                        await client_says(s, "confirm.reply", sent, confirm_id=data["confirm_id"], approved=True)
                    if event["type"] == "computer.commands":
                        for cmd in data["cmds"]:
                            line = cmd["line"]
                            lines.append(line)
                            if line == "hold mouse left":
                                await client_says(s, "client.state", sent, held=["mouse_left"], pointer={"x": 20, "y": 20})
                            ok = not (interrupted and line == "move 30 30")
                            reply = dict(cmd_id=cmd["cmd_id"], ok=ok, at=1.0)
                            if not ok:
                                reply["error"] = interrupted
                            await client_says(s, "computer.command.results", sent, results=[reply])
                    if data.get("label") == "Listening" and lines:
                        break
                await s.job
            assert lines.count("release mouse") == 1
            failures = [ev["data"] for ev in ws.text if ev["type"] == "error"]
            assert [event["code"] for event in failures] == (["drawing_interrupted"] if interrupted else [])
            assert "KeyError" not in str(failures)
            assert ("move 35 35" in lines) != bool(interrupted)
            if interrupted:
                assert lines[-2:] == ["move 20 20", "release mouse"]
                assert len(provider.calls) == 1
        finally:
            await s.close()
    asyncio.run(run())


def test_drawing_budget_keeps_explicit_limits_even_if_default(tmp_path, monkeypatch):
    from freefall.config import load_config

    monkeypatch.delenv("FREEFALL_MAX_TURNS", raising=False)
    path = tmp_path / "config.toml"
    path.write_text("", encoding="utf-8")
    assert load_config(path).max_turns == 60
    assert load_config(path).max_seconds == 900.0
    assert load_config(path).drawing_turns == 60
    assert load_config(path).workflow_turns == 60
    assert load_config(path, {"max_turns": 4}).drawing_turns == 4
    assert load_config(path, {"max_turns": 16}).drawing_turns == 16
    assert load_config(path, {"max_turns": 16}).workflow_turns == 16
    assert load_config(path, {"max_turns": 40}).drawing_turns == 40
    monkeypatch.setenv("FREEFALL_MAX_TURNS", "40")
    assert load_config(path).drawing_turns == 40
    monkeypatch.delenv("FREEFALL_MAX_TURNS")
    path.write_text("max-turns = 40\n", encoding="utf-8")
    assert load_config(path).drawing_turns == 40
    assert load_config(path).workflow_turns == 40
