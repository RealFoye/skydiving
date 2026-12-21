"""A clarification is neither an approval nor a fresh task."""
import asyncio

import pytest

from freefall.providers.fake import FakeProvider
from freefall.server.session import HEADER
from test_action_receipts import exercise, final
from test_protocol_spec import client_says, jpeg
from test_task_questions import QUESTION, codes, scene, tasks


@pytest.mark.parametrize("platform,mode", [("macos", "drive"), ("windows", "background")])
@pytest.mark.parametrize("prompt", ["现在可以开始吗？", "需要我继续吗？", "Shall I proceed?", "Would you like me to start?"])
def test_an_empty_first_permission_question_can_be_replanned_once(monkeypatch, platform, mode, prompt):
    model = FakeProvider(script=[
        f'say "{prompt}"\nclick 3 4\ndone "incorrect"',
        'type "hello"\ndone "typed"',
    ])
    lines, reviews, events = asyncio.run(exercise(
        monkeypatch, '输入“hello”', [model], full=True, platform=platform, mode=mode, question=True))
    assert not [e for e in events if e["type"] in {"task.question", "confirm.request"}]
    assert lines == ['type "hello"', 'done "typed"'] and not reviews
    assert final(events)["state"] == "done"
    assert len(model.calls) == 2
    feedback = model.calls[1]["messages"][-1].content
    assert "No user reply" in feedback and "user_answer" not in feedback


@pytest.mark.parametrize("title,full,prompt", [
    ('输入“hello”', False, "现在可以开始吗？"),
    ('先问我再输入“hello”', True, "可以开始吗？"),
    ('我确认后再输入“hello”', True, "要继续吗？"),
    ("打开浏览器", True, "应该选哪个账号？"),
    ("打开浏览器", True, "要删除这个文件并继续吗？"),
    ("给研发群发消息说周五见", True, "要继续吗？"),
    ("帮我看一下", True, "要继续吗？"),
    ("打开浏览器", True, "Should I submit the form?"),
])
def test_explicit_checkpoints_unknown_details_and_real_choices_still_reach_the_user(monkeypatch, title, full, prompt):
    model = FakeProvider(script=[f'say "{prompt}"', 'done "read"'])
    _, _, events = asyncio.run(exercise(monkeypatch, title, [model], full=full, question=True))
    requests = [e["data"] for e in events if e["type"] == "task.question"]
    assert len(requests) == 1
    assert "user_answer" in model.calls[1]["messages"][-1].content


def test_question_repair_does_not_swallow_a_second_question_or_claim_success(monkeypatch):
    model = FakeProvider(script=['say "继续吗？"', QUESTION, 'done "已打开"'])
    lines, _, events = asyncio.run(exercise(monkeypatch, "打开浏览器", [model], full=True, question=True))
    # Two questions, then an unsupported completion and the existing single
    # retry for a missing action receipt. The second question was shown.
    assert len([e for e in events if e["type"] == "task.question"]) == 1 and len(model.calls) == 4
    assert "No user reply" in model.calls[1]["messages"][-1].content
    assert "user_answer" in model.calls[2]["messages"][-1].content
    assert "No action was acknowledged" in model.calls[3]["messages"][-1].content
    assert final(events)["state"] == "stopped" and not any(line.startswith("open") for line in lines)
    assert any(e["type"] == "error" and e["data"]["code"] == "missing_effect" for e in events)


def test_already_started_tasks_keep_their_question(monkeypatch):
    model = FakeProvider(script=['type "hello"\nsay "可以继续吗？"', 'done "typed"'])
    lines, _, events = asyncio.run(exercise(monkeypatch, '输入“hello”', [model], full=True, question=True))
    assert len([e for e in events if e["type"] == "task.question"]) == 1
    assert lines == ['type "hello"', 'done "typed"']


@pytest.mark.parametrize("answer", [
    "暂停", "先暂停一下。", "停一下", "不用了", "先别发了", "不要再操作了", "请取消这个任务",
    "等一下，我再想想", "先停下", "等会儿", "先别动", "先别发出去", "停下来吧", "Wait a moment!",
    "取消发送", "先别动手", "不要操作，告诉我步骤", "Please pause", "Don't proceed.", "Stop the task",
])
def test_explicit_stop_in_an_answer_cannot_restart_the_original_action(monkeypatch, answer):
    async def run():
        async with scene(monkeypatch, [QUESTION, 'click 10 20\ndone "bad"']) as (s, ws, model, lines, next_event):
            owner = await next_event()
            await client_says(s, "task.answer", [], **owner, answer=answer)
            s.media(HEADER.pack(1, .5, s.ring.seq + 1) + jpeg())
            assert await next_event() is None
            assert codes(ws) == ["question_cancelled"] and tasks(ws)[-1]["state"] == "stopped"
            assert not lines and len(model.calls) == 1

    asyncio.run(run())


@pytest.mark.parametrize("answer", ["等一下的意思", "停下来按钮", "Wait a moment please button", "暂停按钮", "搜索“不要操作”", "上方取消按钮旁边", "Pause menu", "Stop sign", "第二个"])
def test_button_names_inside_an_answer_are_still_data(monkeypatch, answer):
    async def run():
        async with scene(monkeypatch, [QUESTION, 'done "read"']) as (s, ws, model, _, next_event):
            owner = await next_event()
            await client_says(s, "task.answer", [], **owner, answer=answer)
            s.media(HEADER.pack(1, .5, s.ring.seq + 1) + jpeg())
            assert await next_event() is None
            assert not codes(ws) and tasks(ws)[-1]["state"] == "done" and len(model.calls) == 2

    asyncio.run(run())
