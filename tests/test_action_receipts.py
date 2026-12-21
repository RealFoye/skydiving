"""One in-memory client, synthetic observations, no operating system input."""
import asyncio
import json

import pytest

from brain_host import as_brain_host
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server.session import HEADER, Session
from freefall.server.window_session import WindowSession
from test_protocol_spec import FakeWS, client_says, errors, jpeg
from test_window_session import CREATE, FIELD, TABLE


MESSAGE = "给研发群发消息说“周五见”"
BODY = 'type "周五见"'
CLAIM = 'done "已发送"'


async def exercise(monkeypatch, title, models, *, platform="macos", mode="drive", full=False,
                   fail=None, observe=None, question=False):
    """Each model is scoped to one planner. A reply may immediately precede a frame."""
    as_brain_host(monkeypatch, platform)
    ws = FakeWS()
    s = Session(Config(provider="offline-test", decider="local", max_turns=6, app_response_timeout_s=.03,
                       data_dir="", app_notes=False, log_sessions=False), ws)
    await s.create(dict(mode=mode, modes=[mode], platform=platform, drive_consent=mode == "drive",
                        capabilities=["task.questions"] if question else [], full_authority=full))
    assert ws.queue.get_nowait()["type"] == "session.created"
    assert ws.queue.get_nowait()["data"]["label"] == "Listening"
    providers = iter(models)
    monkeypatch.setattr(s, "provider_for", lambda *_: next(providers))
    s.state["frontmost_app"] = "Fixture"
    s.clock.now = lambda: 1.0
    s.media(HEADER.pack(1, 1.0, 1) + jpeg())
    lines, reviews = [], []
    await s.start(title, user=True)
    try:
        async with asyncio.timeout(10):
            while True:
                event = await ws.queue.get()
                assert not errors(event), (event, errors(event))
                d = event["data"]
                if event["type"] == "confirm.request":
                    reviews.append(d["summary"])
                    await client_says(s, "confirm.reply", [], confirm_id=d["confirm_id"], approved=True)
                if event["type"] == "task.question":
                    assert question
                    await client_says(s, "task.answer", [], task_id=d["task_id"], question_id=d["question_id"],
                                      answer="研发群")
                    s.media(HEADER.pack(1, 1.0, s.ring.seq + 1) + jpeg(color="yellow"))
                if event["type"] == "computer.commands":
                    cmd, = d["cmds"]
                    line = cmd["line"]
                    lines.append(line)
                    result = dict(cmd_id=cmd["cmd_id"], at=1.0, ok=line != fail)
                    if line == fail:
                        result["error"] = "element_disabled"
                    if observe:
                        await observe(s, line, result)
                    else:
                        await client_says(s, "computer.command.results", [], results=[result])
                        s.media(HEADER.pack(1, 1.0, s.ring.seq + 1) + jpeg(color="blue"))
                if d.get("label") == "Listening":
                    break
            await s.job
    finally:
        await s.close()
    return lines, reviews, ws.text


def final(events):
    return [e["data"] for e in events if e["type"] == "task.updated"][-1]


def assert_missing(events):
    assert final(events)["state"] == "stopped"
    assert [e["data"]["code"] for e in events if e["type"] == "error"] == ["missing_effect"]
    assert "已发送" not in str(final(events)["notes"])


@pytest.mark.parametrize("platform,shortcut,full", [
    ("macos", "press cmd+return", False), ("macos", "press return", True),
    ("windows", "press ctrl+return", False),
])
def test_failed_body_cannot_be_sent_even_after_replanning(monkeypatch, platform, shortcut, full):
    model = FakeProvider(script=[BODY, shortcut, CLAIM])
    lines, reviews, events = asyncio.run(exercise(
        monkeypatch, MESSAGE, [model], platform=platform, full=full, fail=BODY))
    assert lines == [BODY]
    assert not any("拟发送" in text for text in reviews)
    assert_missing(events)


@pytest.mark.parametrize("full", [False, True])
def test_rejected_send_never_becomes_a_receipt_or_a_retry(monkeypatch, full):
    send = "press cmd+return"
    model = FakeProvider(script=[f"{BODY}\n{send}", CLAIM])
    lines, reviews, events = asyncio.run(exercise(monkeypatch, MESSAGE, [model], full=full, fail=send))
    assert lines == [BODY, send]
    assert sum("拟发送" in text for text in reviews) == int(not full)
    assert_missing(events)


@pytest.mark.parametrize("line", [CLAIM, 'say "已发送"', 'say "Message sent."', 'note "已发送"', "task done 1"])
def test_a_claim_without_a_send_never_reaches_the_client_or_history(monkeypatch, line):
    model = FakeProvider(script=line)
    lines, reviews, events = asyncio.run(exercise(monkeypatch, MESSAGE, [model]))
    assert not lines and not reviews and not any(e["type"] == "say" for e in events)
    assert not any(e["data"]["state"] == "done" for e in events if e["type"] == "task.updated")
    assert_missing(events)


@pytest.mark.parametrize("full", [False, True])
def test_successful_send_keeps_clarification_and_review_policy(monkeypatch, full):
    send = "press cmd+return"
    model = FakeProvider(script=['say "要发到哪个群？"', f"{BODY}\n{send}\n{CLAIM}"])
    lines, reviews, events = asyncio.run(exercise(
        monkeypatch, "发消息说“周五见”", [model], full=full, question=True))
    assert lines == [BODY, send, CLAIM]
    assert sum(e["type"] == "task.question" for e in events) == 1
    assert sum("拟发送" in text for text in reviews) == int(not full)
    if full:
        assert reviews == []
    assert final(events)["state"] == "done"
    assert not [e for e in events if e["type"] == "error"]


@pytest.mark.parametrize("progress", ['say "已完成第一步，接下来发送。"', 'say "Not sent yet. Checking the draft."'])
def test_progress_before_a_send_is_not_a_completion_claim(monkeypatch, progress):
    send = "press cmd+return"
    model = FakeProvider(script=f"{progress}\n{BODY}\n{send}\n{CLAIM}")
    lines, _, events = asyncio.run(exercise(monkeypatch, MESSAGE, [model]))
    assert lines == [progress, BODY, send, CLAIM]
    assert final(events)["state"] == "done"


def test_corrected_body_after_explicit_refusal_needs_its_own_receipt(monkeypatch):
    send = "press return"
    model = FakeProvider(script=[BODY, f"{BODY}\n{send}\n{CLAIM}"])
    failed = False

    async def observe(s, line, result):
        nonlocal failed
        if line == BODY and not failed:
            failed = True
            result.update(ok=False, error="element_disabled")
        await client_says(s, "computer.command.results", [], results=[result])
        s.media(HEADER.pack(1, 1.0, s.ring.seq + 1) + jpeg(color="blue"))

    lines, reviews, events = asyncio.run(exercise(monkeypatch, MESSAGE, [model], observe=observe))
    assert lines == [BODY, BODY, send, CLAIM]
    assert sum("拟发送" in text for text in reviews) == 1
    assert final(events)["state"] == "done"


@pytest.mark.parametrize("uncertain", ["replacement_unverified", "action_unverified", "unverified", "no acknowledgement"])
def test_uncertain_body_is_not_retyped_or_sent(monkeypatch, uncertain):
    model = FakeProvider(script=[BODY, f"{BODY}\npress return\n{CLAIM}"])

    async def observe(s, line, result):
        if line == BODY:
            result.update(ok=False, error=uncertain)
        await client_says(s, "computer.command.results", [], results=[result])

    lines, _, events = asyncio.run(exercise(monkeypatch, MESSAGE, [model], full=True, observe=observe))
    assert lines == [BODY] and len(model.calls) == 1
    assert_missing(events)


def test_unrelated_and_contradictory_replies_cannot_confirm_a_send(monkeypatch):
    send = "press cmd+return"
    model = FakeProvider(script=f"{BODY}\n{send}\n{CLAIM}")

    async def observe(s, line, result):
        if line == send:
            key = result["cmd_id"]
            with pytest.raises(ValueError):
                await s.receive(json.dumps(dict(type="computer.command.results", session="different",
                                                data=dict(results=[result]))))
            await s.receive(json.dumps(dict(type="ax.result", data=dict(query_id=key, ok=True))))
            await client_says(s, "computer.command.results", [], results=[dict(result, cmd_id="c_000000000001")])
            assert not s.pending[key].done()
            result["error"] = "action_unverified"
        await client_says(s, "computer.command.results", [], results=[result])

    lines, _, events = asyncio.run(exercise(monkeypatch, MESSAGE, [model], observe=observe))
    assert lines == [BODY, send]
    assert_missing(events)


def test_a_legacy_envelope_without_session_keeps_its_own_receipt(monkeypatch):
    send = "press cmd+return"
    model = FakeProvider(script=f"{BODY}\n{send}\n{CLAIM}")

    async def observe(s, line, result):
        event = dict(type="computer.command.results", data=dict(results=[result]))
        if line == BODY:
            event["session"] = None
        await s.receive(json.dumps(event))

    lines, _, events = asyncio.run(exercise(monkeypatch, MESSAGE, [model], observe=observe))
    assert lines == [BODY, send, CLAIM]
    assert final(events)["state"] == "done"


def test_receipt_for_an_earlier_step_cannot_complete_a_later_send(monkeypatch):
    first, second = "先发消息说“周五见”，", "然后发消息说“周六见”"
    plan = [dict(text=first, kind="act", needs=[]), dict(text=second, kind="act", needs=[1])]
    send = "press cmd+return"
    models = [FakeProvider(script=[json.dumps(plan), f'{BODY}\n{send}\ndone "第一条已发"']),
              FakeProvider(script=CLAIM)]
    lines, _, events = asyncio.run(exercise(monkeypatch, first + second, models, mode="background"))
    assert lines == [BODY, send, 'done "第一条已发"']
    assert_missing(events)


@pytest.mark.parametrize("platform", ["macos", "windows"])
@pytest.mark.parametrize("delayed_resume", [False, True])
def test_dependent_read_uses_frame_after_ack_in_the_same_tick(monkeypatch, platform, delayed_resume):
    first, second = "先点击按钮，", "然后读标题"
    plan = [dict(text=first, kind="act", needs=[]), dict(text=second, kind="read", needs=[1])]
    observed = []

    class Reader(FakeProvider):
        async def stream(self, *args, images=(), **kwargs):
            observed.extend(f.seq for f in images)
            yield '{"ok":true,"value":"第二页"}'

    async def observe(s, line, result):
        if line.startswith("click "):
            s.media(HEADER.pack(1, 1.0, 2) + jpeg(color="red"))
            await client_says(s, "computer.command.results", [], results=[result])
            s.media(HEADER.pack(1, 1.0, 3) + jpeg(color="blue"))
            # A duplicate after the frame must not move the receipt forward.
            await client_says(s, "computer.command.results", [], results=[result])
            if delayed_resume:
                s.clock.now = lambda: 1.25
        else:
            await client_says(s, "computer.command.results", [], results=[result])

    models = [FakeProvider(script=[json.dumps(plan), 'click 12 12\ndone "已点"']), Reader()]
    lines, _, events = asyncio.run(exercise(monkeypatch, first + second, models, platform=platform,
                                            mode="background", observe=observe))
    assert lines == ["click 12 12", 'done "已点"']
    assert observed == [3] and final(events)["state"] == "done"
    clocks = [e["data"] for e in events if e["type"] == "clock.report" and
              e["data"]["cmd_id"] == "c_000000000001"]
    assert clocks[-1]["app"] == 0.0


def test_pre_ack_change_is_not_a_new_observation(monkeypatch):
    first, second = "先点击按钮，", "然后读标题"
    plan = [dict(text=first, kind="act", needs=[]), dict(text=second, kind="read", needs=[1])]

    async def observe(s, line, result):
        if line.startswith("click "):
            s.media(HEADER.pack(1, 1.0, 2) + jpeg(color="red"))
        await client_says(s, "computer.command.results", [], results=[result])

    reader = FakeProvider(script='{"ok":true,"value":"stale"}')
    models = [FakeProvider(script=[json.dumps(plan), 'click 12 12\ndone "已点"']), reader]
    lines, _, events = asyncio.run(exercise(monkeypatch, first + second, models, mode="background", observe=observe))
    assert lines == ["click 12 12", 'done "已点"'] and not reader.calls
    assert final(events)["state"] == "stopped"
    assert [e["data"]["code"] for e in events if e["type"] == "error"] == ["unverified"]


@pytest.mark.parametrize("accepted", [False, True])
def test_windows_control_only_sender_binds_the_named_button_receipt(monkeypatch, accepted):
    as_brain_host(monkeypatch, "windows")

    async def run():
        ws = FakeWS()
        body, send = 'type #1 "周五见"', "press #2"
        model = FakeProvider(script=[body, f"{send}\n{CLAIM}"])
        s = WindowSession(Config(provider="window-session", decider="local", data_dir="", app_notes=False,
                                 app_response_timeout_s=.02), ws, factory=lambda: model, pictures=False)
        s.clock.now = lambda: 1.0
        field = dict(FIELD, title="正文")
        button = dict(FIELD, n=2, x=75, role="button", title="发送")
        try:
            await s.create(CREATE)
            await client_says(s, "ax.elements", [], **dict(TABLE, elements=[field, button]))
            await client_says(s, "input.text.append", [], text=MESSAGE)
            lines = []
            async with asyncio.timeout(5):
                while True:
                    event = await ws.queue.get()
                    assert not errors(event), event
                    d = event["data"]
                    if event["type"] == "confirm.request":
                        await client_says(s, "confirm.reply", [], confirm_id=d["confirm_id"], approved=True)
                    if event["type"] == "computer.commands":
                        cmd, = d["cmds"]
                        lines.append(cmd["line"])
                        receipt = dict(cmd_id=cmd["cmd_id"], at=1.0, ok=True)
                        if lines[-1] == send:
                            assert cmd["element"] == {"table": "v2", "n": 2}
                            if not accepted:
                                receipt.update(ok=False, error="element_disabled")
                        await client_says(s, "computer.command.results", [], results=[receipt])
                        if lines[-1] == body:
                            await client_says(s, "ax.elements", [], **dict(
                                TABLE, table="v2", frame_seq=2, elements=[dict(field, title="已输入"), button]))
                    if d.get("label") == "Listening" and lines:
                        break
                await s.job
            assert lines == [body, send] + ([CLAIM] if accepted else [])
            assert len(model.calls) == 2 and all(not c["images"] for c in model.calls)
            if accepted:
                assert final(ws.text)["state"] == "done"
            else:
                assert_missing(ws.text)
        finally:
            await s.close()

    asyncio.run(run())
