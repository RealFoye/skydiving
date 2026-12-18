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


@pytest.mark.parametrize("space", ["pixels", "norm1000"])
def test_strokes_are_atomic_bounded_and_use_real_drag_events(space):
    assert native_drawing("在备忘录用画笔画小猪") and native_drawing("sketch a fish in a blank canvas")
    assert not native_drawing("在备忘录画一只小猪，插入PNG")
    assert not native_drawing("发消息说“画一只小猪”")
    path = "penpath 10 10 60 42 15 90\n"
    assert not any(isinstance(c, Command) for c in LineParser().feed(path))
    p = LineParser(width=128, height=96, space=space, native_pen=True)
    assert p.feed("stroke 1 1 2 2\n")[0].verb == "stroke"
    assert p.feed(path[:13]) == []
    cmds = p.feed(path[13:])
    assert [c.verb for c in cmds] == ["move", "hold", "move", "move", "release"]
    held = HeldState()
    events = [event.kind for c in cmds for event in plan_events(c, Mapping(128, 96, 0, 0, 128, 96), held)]
    assert events == ["mouse_move", "mouse_down", "mouse_drag", "mouse_drag", "mouse_up"]
    assert release_all(held) == []
    for c in cmds[:3]:
        plan_events(c, Mapping(128, 96, 0, 0, 128, 96), held)
    assert [e.kind for e in release_all(held)] == ["mouse_up"]
    for line in ["penpath 1 1 4", "penpath 1 1 5000 5000", "penpath 0 0 10 10 click 5 5", "penpath" + " 1 1" * 25]:
        outcome = p.feed(line + "\n")
        assert len(outcome) == 1 and isinstance(outcome[0], Rejected)
    for _ in range(5):
        assert len(p.feed(path)) == 5
    assert isinstance(p.feed(path)[0], Rejected)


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
        assert (await gate.finalize(parse_line("click 13 12"), Verdict("allow"))).action == "deny"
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
                            capabilities=["draw"]))
        model = FakeProvider(script=script)
        monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: model)
        s.media(HEADER.pack(1, 0.5, 17) + jpeg())
        ws.queue.get_nowait()
        ws.queue.get_nowait()
        try:
            await s.start("在备忘录里用画笔画一只小猪", user=True)
            await drive(s, ws, [], lambda event: event["data"].get("label") == "Listening",
                        approve=lambda d: dragged and d["summary"].startswith("hold mouse left · 笔画 / Stroke (20, 20)"))
            await s.job
            lines = [c["line"] for ev in ws.text if ev["type"] == "computer.commands" for c in ev["data"]["cmds"]]
            assert ("penpath X1" in model.calls[0]["messages"][0].content) == (mode == "drive")
            if mode == "drive":
                assert "钢笔" in model.calls[0]["messages"][0].content
                assert "Do not repeat a partial drawing" in model.calls[0]["messages"][0].content
            assert ("hold mouse left" in lines) == dragged
            if dragged:
                assert lines[:5] == ["move 20 20", "hold mouse left", "move 30 35", "move 34 22", "release mouse"]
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


def test_live_stroke_uses_checked_new_frame_for_its_own_ink_only():
    from io import BytesIO
    from PIL import Image, ImageDraw
    from freefall.server.dispatch import PenStroke, stale
    from freefall.types import Frame

    def picture(extra=False):
        screen = Image.new("RGB", (128, 96), "white")
        ink = ImageDraw.Draw(screen)
        ink.line([(30, 30), (50, 30)], fill="black", width=3)
        if extra:
            ink.rectangle((78, 10, 125, 60), fill="gray")
        output = BytesIO()
        screen.save(output, format="JPEG")
        return Frame(output.getvalue(), 128, 96, 8.2, seq=18)

    model = Frame(jpeg(), 128, 96, 0.1, seq=1)
    path = LineParser(width=128, height=96, native_pen=True).feed("penpath 30 30 50 30 55 31 90 37\n")
    tip = path[3]
    assert stale(tip, model, picture(), 8.3)  # the old point check sees ink
    gesture = PenStroke(path[1].pen_path, model, "Notes", 8.0)
    assert gesture.accepts(path[2], model, "Notes", 8.1)
    gesture.index += 1  # acknowledged
    assert gesture.accepts(tip, picture(), "Notes", 8.3)
    gesture.index += 1
    assert not gesture.accepts(path[4], picture(extra=True), "Notes", 8.4)
    assert not gesture.accepts(path[4], picture(), "Other", 8.4)
    sheet = picture()
    sheet.meta["windows"] = 2
    assert not gesture.accepts(path[4], sheet, "Notes", 8.4)
    assert not gesture.accepts(path[4], picture(), "Notes", 10)
    assert not gesture.accepts(parse_line("move 90 37"), picture(), "Notes", 8.4)


@pytest.mark.parametrize("interrupted", ["stale_target", "gesture_interrupted", None])
def test_client_reports_mouse_down_between_moves_and_end_of_task(monkeypatch, interrupted):
    """A real client publishes mouse_left during long drags. Feed the state back
    even on a refused move so cleanup cannot obscure the original error."""
    as_brain_host(monkeypatch, "macos")

    async def run():
        ws = FakeWS()
        s = Session(Config(provider="offline-test", decider="fake", app_response_timeout_s=0.01), ws)
        await s.create(dict(mode="drive", drive_consent=True, modes=["drive"], platform="macos"))
        provider = FakeProvider(script='penpath 20 20 25 25 30 30 35 35\ndone "drawn"')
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
                        assert data["summary"].startswith("hold mouse left · 笔画 / Stroke (20, 20)")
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


# A closed outline, two eyes, a snout and two nostrils. No user capture.
PIG_PATHS = (
    ((67, 54), (53, 20), (85, 32), (101, 28), (136, 28), (155, 33), (186, 20), (172, 54),
     (189, 75), (192, 105), (182, 126), (158, 143), (120, 151), (80, 143), (58, 126),
     (48, 105), (51, 75), (67, 54)),
    ((92, 72), (89, 77), (93, 81), (96, 76), (92, 72)),
    ((148, 72), (145, 77), (149, 81), (152, 76), (148, 72)),
    ((85, 109), (92, 98), (120, 93), (148, 98), (155, 109), (148, 121), (120, 126), (92, 121), (85, 109)),
    ((106, 105), (106, 114)), ((134, 105), (134, 114)),
)


def test_six_live_paths_with_changing_ink_keep_their_own_sequence(monkeypatch):
    from io import BytesIO
    from PIL import Image, ImageDraw
    from freefall.types import Frame

    as_brain_host(monkeypatch, "macos")

    async def run():
        s = Session(Config(provider="fake", decider="fake"), FakeWS())
        await s.create(dict(mode="drive", drive_consent=True, modes=["drive"], platform="macos"))
        s.state["frontmost_app"] = "Test Canvas"
        sink = s.brain().executor
        canvas = Image.new("RGB", (240, 170), "white")
        ink = ImageDraw.Draw(canvas)
        planned = s.ring.push(Frame(jpeg(240, 170), 240, 170, s.clock.now() - 8, meta={"scale": 2.0}))
        s.request = AsyncMock(return_value={"ok": True})
        parser = LineParser(width=240, height=170, native_pen=True)
        s.cmd_id = "c_000000000001"
        acknowledged = []
        try:
            for path in PIG_PATHS:
                down, previous = False, None
                commands = parser.feed("penpath " + " ".join(f"{x} {y}" for x, y in path) + "\n")
                for cmd in commands:
                    latest = s.ring.newest()
                    result = await sink.execute(cmd, planned)
                    assert not result.error, cmd.raw
                    item = s.request.call_args.kwargs["cmds"][0]
                    acknowledged.append(item["line"])
                    if cmd.verb == "move":
                        point = (cmd.args["x"], cmd.args["y"])
                        assert item["frame_seq"] == latest.seq
                        if down:
                            ink.line([previous, point], width=3, fill="black")
                            buf = BytesIO()
                            canvas.save(buf, "JPEG")
                            next_frame = s.ring.push(Frame(buf.getvalue(), 240, 170, s.clock.now()))
                            if next_frame.seq == 2:
                                asyncio.get_running_loop().call_soon(next_frame.meta.update, {"scale": 2.0})
                            else:
                                next_frame.meta["scale"] = 2.0
                        previous = point
                    else:
                        down = cmd.verb == "hold"
                        s.state["held"] = ["mouse_left"] if down else []
                        sink.sync_held()
            assert acknowledged.count("hold mouse left") == acknowledged.count("release mouse") == 6
            assert len(acknowledged) == sum(len(p) + 2 for p in PIG_PATHS)
            assert not sink.held.button
            # No immunity for unrelated input near the ink.
            assert (await sink.execute(parse_line("click 106 114"), planned)).error == "stale_target"
        finally:
            await s.close()
    asyncio.run(run())


@pytest.mark.parametrize("change", ["app", "missing", "geometry", "stop", "popup", "denied", "background"])
def test_pen_guard_stops_before_dispatch_on_changed_target(monkeypatch, change):
    from freefall.types import Frame

    as_brain_host(monkeypatch, "macos")

    async def run():
        s = Session(Config(provider="fake", decider="fake"), FakeWS())
        await s.create(dict(mode="drive", drive_consent=True, modes=["drive"], platform="macos"))
        s.state["frontmost_app"] = "Test Canvas"
        sink = s.brain().executor
        planned = s.ring.push(Frame(jpeg(), 128, 96, 0, meta={"scale": 2.0}))
        s.request = AsyncMock(return_value={"ok": True})
        path = LineParser(width=128, height=96, native_pen=True).feed("penpath 10 20 60 80 110 30\n")
        s.cmd_id = "c_000000000001"
        try:
            for cmd in path[:3]:
                assert not (await sink.execute(cmd, planned)).error
            fresh = s.ring.push(Frame(jpeg(color="gray" if change == "popup" else "white"), 128, 96, s.clock.now()))
            if change == "app":
                s.state["frontmost_app"] = "Other"
            if change == "stop":
                asyncio.get_running_loop().call_soon(setattr, s, "stopping", True)
            if change == "denied":
                asyncio.get_running_loop().call_soon(setattr, s, "consent", False)
            if change != "missing":
                asyncio.get_running_loop().call_soon(fresh.meta.update, {"scale": 1.0 if change == "geometry" else 2.0})
            if change == "background":
                s.mode = "background"
            expected = "mode_unavailable" if change == "background" else "stale_target"
            assert (await sink.execute(path[3], planned)).error == expected
            assert s.request.await_count == 3
        finally:
            s.stopping = False
            await s.close()
    asyncio.run(run())


@pytest.mark.parametrize("case", [
    "progress", "english", "partial_done", "question", "blocked", "no_progress", "stale",
    "popup", "switch", "held", "duplicate", "new_note", "no_ink", "explicit_limit", "stop",
    "false_done", "blocked_done", "no_last_ink", "late_switch", "no_ack", "delayed_frame",
])
def test_drawing_continues_only_after_verified_progress(monkeypatch, case):
    """Offline reproduction: 3 setup turns, a stale first move, 6 pen
    releases, then a progress report on turn 6. No real apps or input."""
    from io import BytesIO
    from PIL import Image, ImageDraw
    from freefall.config import load_config
    from freefall.decide.fake import FakeDecider

    as_brain_host(monkeypatch, "macos")
    progress = 'say "已画出部分笔画，但图案尚未完成。"'
    partial = {
        "question": 'say "还没画完，要继续吗？"',
        "blocked": 'say "还没画完，请先重新选择画笔。"',
        "blocked_done": 'done "还没画完，请先选择画笔。"',
        "english": 'say "The drawing is not finished yet."',
        "partial_done": 'done "只画了部分，还没画完。"',
    }.get(case, progress)
    batch = "\n".join("penpath " + " ".join(f"{x} {y}" for x, y in path) for path in PIG_PATHS)
    next_line = {
        "duplicate": batch.splitlines()[0],
        "new_note": "press cmd+n",
        "no_progress": progress,
        "false_done": 'done "画好了"',
    }.get(case, "penpath 92 132 120 140 148 132")
    script = ['open "Notes"', "press cmd+n", "click 20 20", "penpath 18 20 26 20",
              batch, partial, next_line, 'done "画好并已检查"']

    async def run():
        ws = FakeWS()
        cfg = Config(provider="offline-test", decider="fake", app_response_timeout_s=0.01)
        if case == "explicit_limit":
            cfg = load_config(overrides={"provider": "offline-test", "decider": "fake",
                                         "app_response_timeout_s": 0.01, "max_turns": 6})
        s = Session(cfg, ws)
        await s.create(dict(mode="drive", drive_consent=True, modes=["drive"], platform="macos"))
        s.state["frontmost_app"] = "Notes"
        provider = FakeProvider(script=script)
        monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: provider)
        monkeypatch.setattr("freefall.server.session.get_decider", lambda *_: FakeDecider({"risk": 0, "step_done": 1}))
        if case == "late_switch":
            original = provider.stream

            async def switched(*args, **kwargs):
                async for part in original(*args, **kwargs):
                    if len(provider.calls) == 7:
                        s.state["frontmost_app"] = "Other"
                    yield part

            provider.stream = switched
        seq = 0
        canvas = Image.new("RGB", (240, 170), "white")
        ink = ImageDraw.Draw(canvas)

        def capture():
            nonlocal seq
            seq += 1
            buf = BytesIO()
            canvas.save(buf, "JPEG")
            s.media(HEADER.pack(1, 0.5, seq) + buf.getvalue())

        capture()
        sent, lines, releases = [], [], 0
        # The delayed case publishes the first post-release frame only
        # when the planner actually waits for it, independent of CPU load.
        wait_for = s.ring.wait_for
        delivered = False

        async def delayed_frame(predicate, *args, **kwargs):
            nonlocal delivered
            if not delivered and lines and lines[-1] == partial:
                delivered = True
                capture()
            return await wait_for(predicate, *args, **kwargs)

        if case == "delayed_frame":
            monkeypatch.setattr(s.ring, "wait_for", delayed_frame)
        await s.start("在备忘录用画笔手绘一幅图", user=True)
        try:
            async with asyncio.timeout(5):
                while True:
                    ev = await ws.queue.get()
                    d = ev["data"]
                    if ev["type"] == "confirm.request":
                        assert d["summary"] == "click 20 20" or d["summary"].startswith("hold mouse left · 笔画 / Stroke ")
                        await client_says(s, "confirm.reply", sent, confirm_id=d["confirm_id"], approved=True)
                    if ev["type"] == "computer.commands":
                        cmd, = d["cmds"]
                        line = cmd["line"]
                        lines.append(line)
                        refused = line == "move 18 20"
                        reply = dict(cmd_id=cmd["cmd_id"], ok=not refused, at=1.0)
                        if refused:
                            reply["error"] = "stale_target"
                            capture()
                        if line == "release mouse":
                            releases += 1
                            if case == "no_ack" and releases == 6:
                                reply.update(ok=False, error="no acknowledgement")
                            if case != "no_ink" and not (case == "no_last_ink" and releases > 6):
                                path = PIG_PATHS[releases - 1] if releases <= 6 else ((92, 132), (120, 140), (148, 132))
                                ink.line(path, width=3, fill="black")
                            if case != "stale" and releases < 6:
                                capture()
                        if line == 'done "画好并已检查"':
                            capture()
                        if line == partial:
                            if case not in ("stale", "delayed_frame"):
                                capture()
                            if case == "switch":
                                s.state["frontmost_app"] = "Other"
                            if case == "held":
                                s.state["held"] = ["mouse_left"]
                            if case == "popup":
                                ink.rectangle((65, 65, 190, 124), fill="gray")
                                capture()
                            if case == "stop":
                                await s.stop()
                                break
                        await client_says(s, "computer.command.results", sent, results=[reply])
                    if d.get("label") == "Listening" and lines:
                        break
                if case != "stop":
                    await s.job
            updates = [ev["data"] for ev in ws.text if ev["type"] == "task.updated"]
            assert lines.count("press cmd+n") == 1
            assert lines.count("hold mouse left") == releases - int(case == "no_ack")
            assert lines.count("move 67 54") == 2  # both ends of the outline, never redrawn
            if case in ("progress", "english", "partial_done", "delayed_frame"):
                assert releases == 7
                assert len(provider.calls) == 8
                assert "6 acknowledged" in provider.calls[6]["messages"][1].content
                assert updates[-1]["state"] == "done"
                assert not any(ev["type"] == "error" for ev in ws.text)
            else:
                assert releases == (7 if case in ("no_last_ink", "no_ack") else 6)
                assert updates[-1]["state"] == "stopped"
                expected = 7 if case in ("no_progress", "duplicate", "new_note", "false_done", "late_switch") else 6
                assert len(provider.calls) == {"no_last_ink": 8, "no_ack": 5}.get(case, expected)
        finally:
            await s.close()

    asyncio.run(run())


def test_drawing_budget_keeps_explicit_limits_even_if_default(tmp_path, monkeypatch):
    from freefall.config import load_config

    monkeypatch.delenv("FREEFALL_MAX_TURNS", raising=False)
    path = tmp_path / "config.toml"
    path.write_text("", encoding="utf-8")
    assert load_config(path).max_turns == 16
    assert load_config(path).drawing_turns == 20
    assert load_config(path).workflow_turns == 20
    assert load_config(path, {"max_turns": 4}).drawing_turns == 4
    assert load_config(path, {"max_turns": 16}).drawing_turns == 16
    assert load_config(path, {"max_turns": 16}).workflow_turns == 16
    monkeypatch.setenv("FREEFALL_MAX_TURNS", "16")
    assert load_config(path).drawing_turns == 16
    monkeypatch.delenv("FREEFALL_MAX_TURNS")
    path.write_text("max-turns = 16\n", encoding="utf-8")
    assert load_config(path).drawing_turns == 16
    assert load_config(path).workflow_turns == 16


def test_a_drawing_never_restarts_on_repeated_progress(monkeypatch):
    from freefall.server.pen import PenProgress

    pen = PenProgress()
    monkeypatch.setattr(pen, "visible", lambda _: True)
    assert not pen.request(None)
    for i in range(3):
        pen.paths.add(((10, i), (50, i)))
        assert pen.request(None) == (i < 2)
        assert not pen.request(None)
    reversed_path = LineParser(width=128, height=96, native_pen=True).feed("penpath 50 1 10 1\n")
    assert not pen.allows(reversed_path[0])
    assert not pen.allows(parse_line("click 30 30"))
    assert not pen.allows(parse_line("press cmd+n"))
