"""One live, scoped clarification. There is no OS input, network or real model."""
import asyncio
import json
from contextlib import asynccontextmanager

import pytest

from brain_host import as_brain_host
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server.session import HEADER, Session
from test_protocol_spec import FakeWS, client_says, errors, jpeg


QUESTION = 'say "你想看哪个标签页？"'
REQUEST = "告诉我那个标签页的标题"


@asynccontextmanager
async def scene(monkeypatch, script, *, negotiated=True, user=True, request=REQUEST):
    as_brain_host(monkeypatch, "macos")
    ws = FakeWS()
    s = Session(Config(provider="offline-test", decider="fake", max_turns=8,
                       app_response_timeout_s=.02), ws)
    await s.create(dict(client="Skydiving.app/0.1.0-alpha", mode="drive", drive_consent=True, modes=["drive"],
                        platform="macos", capabilities=["task.questions"] if negotiated else []))
    assert ws.queue.get_nowait()["type"] == "session.created"
    assert ws.queue.get_nowait()["data"]["label"] == "Listening"
    model = FakeProvider(script=script)
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: model)
    s.state["frontmost_app"] = "Safari"
    s.media(HEADER.pack(1, .5, 1) + jpeg())
    s.memory = "Brief answers"
    await s.start(request, user=user)
    lines = []

    async def until_question_or_end():
        async with asyncio.timeout(10):
            while True:
                event = await ws.queue.get()
                assert not errors(event), (event, errors(event))
                data = event["data"]
                if event["type"] == "computer.commands":
                    for cmd in data["cmds"]:
                        lines.append(cmd["line"])
                        await client_says(s, "computer.command.results", [],
                                          results=[dict(cmd_id=cmd["cmd_id"], ok=True, at=1.0)])
                        s.media(HEADER.pack(1, .5, s.ring.seq + 1) + jpeg())
                if event["type"] == "task.question":
                    return dict(task_id=data["task_id"], question_id=data["question_id"])
                if data.get("label") == "Listening":
                    await s.job
                    return None

    try:
        yield s, ws, model, lines, until_question_or_end
    finally:
        await s.close()


def codes(ws):
    return [e["data"]["code"] for e in ws.text if e["type"] == "error"]


def tasks(ws):
    return [e["data"] for e in ws.text if e["type"] == "task.updated"]


def test_one_answer_resumes_the_same_task_on_a_new_frame(monkeypatch):
    async def run():
        script = [QUESTION + '\npress cmd+w\ndone "too early"', 'done "标题是欢迎"']
        async with scene(monkeypatch, script) as (s, ws, model, lines, next_event):
            owner = await next_event()
            assert owner and owner["task_id"] == str(s.current)
            assert "say" not in [e["type"] for e in ws.text] and not lines
            assert not s.job.done() and len(model.calls) == 1
            assert "press cmd+w" not in lines and not any(line.startswith("done") for line in lines)
            await client_says(s, "confirm.reply", [], confirm_id=owner["question_id"], approved=True)
            for fields in [dict(task_id="99"), dict(question_id="0" * 32), dict(approved=True),
                           dict(answer="  "), dict(answer="\nA"), dict(answer="z" * 1001), dict(answer=42)]:
                with pytest.raises(ValueError):
                    await s.receive(json.dumps(dict(type="task.answer", session=s.id,
                                                    data={**owner, "answer": "x", **fields})))
            with pytest.raises(ValueError):
                await s.receive(json.dumps(dict(type="task.answer", session="other", data={**owner, "answer": "x"})))
            assert not s.question[2].done()
            await client_says(s, "task.answer", [], **owner, answer="第 2 个标签页")
            with pytest.raises(ValueError):
                await client_says(s, "task.answer", [], **owner, answer="第 3 个标签页")
            await asyncio.sleep(.03)
            assert len(model.calls) == 1 and not s.job.done()
            s.state["frontmost_app"] = "Firefox"
            s.media(HEADER.pack(1, .5, s.ring.seq + 1) + jpeg(color="blue"))
            assert await next_event() is None
            assert not codes(ws) and s.question is None and len(model.calls) == 2
            context = model.calls[-1]["messages"][-1].content
            assert "第 2 个标签页" in context and "第 3 个标签页" not in context
            assert "Firefox" in context and "Safari" not in context
            assert all(str(t["task_id"]) == owner["task_id"] and t["title"] == REQUEST for t in tasks(ws))
            assert tasks(ws)[-1]["state"] == "done"
            assert "第 2 个标签页" not in str(s.history) + str(ws.text)
    asyncio.run(run())


@pytest.mark.parametrize("scope", ["user-input", "escape", "permission"])
def test_interruption_during_a_question_never_resumes(monkeypatch, scope):
    async def run():
        async with scene(monkeypatch, [QUESTION, "press cmd+w"]) as (s, ws, model, lines, next_event):
            owner = await next_event()
            await client_says(s, "computer.input.nack", [], scope=scope, cmd_ids=[], released=[])
            assert not s.question and s.job.done() and len(model.calls) == 1 and "press cmd+w" not in lines
            with pytest.raises(ValueError):
                await client_says(s, "task.answer", [], **owner, answer="太迟了")
            assert tasks(ws)[-1]["state"] == "stopped" and tasks(ws)[-1]["stop_reason"] == scope
            assert not codes(ws)
    asyncio.run(run())


@pytest.mark.parametrize("negotiated,user", [(False, True), (True, False)])
def test_no_question_event_for_legacy_or_untrusted_tasks(monkeypatch, negotiated, user):
    async def run():
        async with scene(monkeypatch, [QUESTION], negotiated=negotiated, user=user) as (_, ws, _, _, next_event):
            assert await next_event() is None
            assert not codes(ws) and tasks(ws)[-1]["notes"]
    asyncio.run(run())


@pytest.mark.parametrize("reply,code", [(None, "question_timeout"), ("stop", "question_cancelled"),
                                         ("第二个", "question_no_frame")])
def test_timeout_stop_and_no_fresh_frame_do_not_continue(monkeypatch, reply, code):
    async def run():
        monkeypatch.setattr("freefall.server.session.QUESTION_TIMEOUT_S", 1)
        async with scene(monkeypatch, [QUESTION, "press cmd+w"]) as (s, ws, model, lines, next_event):
            owner = await next_event()
            assert owner
            if reply:
                await client_says(s, "task.answer", [], **owner, answer=reply)
            assert await next_event() is None
            assert codes(ws) == [code] and tasks(ws)[-1]["state"] == "stopped"
            assert not s.question and len(model.calls) == 1 and "press cmd+w" not in lines
    asyncio.run(run())


def test_no_sensitive_prompt_and_limited_round_trips(monkeypatch):
    async def run():
        async with scene(monkeypatch, ['say "请提供验证码？"']) as (_, ws, _, _, next_event):
            assert await next_event() is None and codes(ws) == ["question_unavailable"]
            assert "验证码" not in str(ws.text)
        async with scene(monkeypatch, [QUESTION]) as (s, ws, _, _, next_event):
            for i in range(3):
                owner = await next_event()
                assert owner
                await client_says(s, "task.answer", [], **owner, answer=str(i))
                s.media(HEADER.pack(1, .5, s.ring.seq + 1) + jpeg())
            assert await next_event() is None and codes(ws) == ["question_unavailable"]
    asyncio.run(run())


@pytest.mark.parametrize("line", ['say "我没能打开画笔。"', 'say "I cannot see the target window."'])
def test_blocked_say_is_not_a_success(monkeypatch, line):
    async def run():
        async with scene(monkeypatch, [line]) as (_, ws, _, _, next_event):
            assert await next_event() is None and codes(ws) == ["unverified"]
            assert tasks(ws)[-1]["state"] == "stopped"
    asyncio.run(run())


def test_distinct_questions_do_not_lower_the_desktop_turn_limit(monkeypatch):
    async def run():
        script = [f'say "Which tab for item {i}?"' for i in range(4)] + ['done "Checked"']
        async with scene(monkeypatch, script) as (s, ws, model, _, next_event):
            for i in range(4):
                owner = await next_event()
                assert owner
                await client_says(s, "task.answer", [], **owner, answer=str(i+1))
                s.media(HEADER.pack(1, .5, s.ring.seq + 1) + jpeg())
            assert await next_event() is None and not codes(ws) and len(model.calls) == 5
    asyncio.run(run())
