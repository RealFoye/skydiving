"""Canvas completion and recovery with generated pixels and fake clients only."""
import asyncio

import pytest

from brain_host import as_brain_host
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server.pen import CanvasPolicy, ink_visible, stroke_only_change
from freefall.server.session import HEADER, Session
from freefall.server.window_session import run_session
from freefall.types import Frame
from test_canvas_recovery import TREE, scene, view
from test_pen_strokes import _draw, drag_line, legacy_pen, picture
from test_protocol_spec import FakeWS
from test_window_session import Pipe
from test_window_strokes import PAINT

TRUNK = ((120, 155), (120, 120), (120, 85))
CROWN = ((120, 85), (65, 85), (120, 15), (175, 85), (120, 85))
FIRST = "penpath 120 155 120 120 120 85"
REVERSE = "penpath 120 85 120 120 120 155"
SECOND = "penpath 120 85 65 85 120 15 175 85 120 85"
PARTIAL = 'done "只画了树干，还没画完。"'
FINISH = 'done "完成了整棵树。"'


def canvas(*paths):
    return Frame(picture(paths, size=(400, 400)), 400, 400, 0)


@pytest.mark.parametrize("progress", [
    PARTIAL, 'done "I only drew the trunk. The tree is unfinished."',
    'say "树干画好了，还需要画树冠。"', 'note "仅画了树干，树冠尚未完成。"',
    'answer "我只完成了树干。"', 'say "只画了树干。"\ndone "完成"',
    'done "画了一半，还差树冠。"'])
def test_partial_progress_never_closes_the_drawing(monkeypatch, progress):
    lines, errors, calls = asyncio.run(scene(monkeypatch, TREE, [
        FIRST + "\n" + progress, 'task done 1\nsay "已经画好了"\ndone "完成"',
        REVERSE + "\n" + SECOND + "\n" + FINISH,
    ], images=[canvas(TRUNK), canvas(TRUNK, CROWN)]))
    assert len(calls) == 3 and not errors
    assert "pen strokes so far" in calls[1]
    assert 'say "已经画好了"' not in lines
    assert [line for line in lines if line.startswith(("drag ", "task ", "done "))] == [
        drag_line(TRUNK), drag_line(CROWN), FINISH]


@pytest.mark.parametrize("progress", ['say "还没画完。"', PARTIAL])
def test_progress_on_a_separate_turn_still_resumes_with_one_approval(monkeypatch, progress):
    model, strokes, asked, state, errors = asyncio.run(_draw(monkeypatch, [
        FIRST, progress, FIRST + "\n" + SECOND + "\n" + FINISH,
    ], request=TREE))
    assert len(model.calls) == 3 and len(asked) == 1
    assert strokes == [drag_line(TRUNK), drag_line(CROWN)] and state == "done" and not errors


def test_no_transient_green_state_or_terminal_line_before_the_verified_correction(monkeypatch):
    ws = FakeWS()
    monkeypatch.setattr("test_canvas_recovery.FakeWS", lambda: ws)
    _, errors, _ = asyncio.run(scene(monkeypatch, TREE, [
        FIRST + '\ntask done 1\nnote "只画了树干。"\ndone "完成"',
        SECOND + "\n" + FINISH,
    ], images=[canvas(TRUNK), canvas(TRUNK, CROWN)]))
    assert not errors
    events = ws.text
    completed = [i for i, event in enumerate(events)
                 if event["type"] == "task.updated" and event["data"]["state"] == "done"]
    terminal = [(i, cmd["line"]) for i, e in enumerate(events) if e["type"] == "computer.commands"
                for cmd in e["data"]["cmds"] if cmd["line"].startswith(("task done", "done "))]
    assert [line for _, line in terminal] == [FINISH] and min(completed) > terminal[0][0]


@pytest.mark.parametrize("report", [
    'done "还没画完，要继续吗？"', 'done "只画了树干，先暂停。"',
    'say "尚未完成，请停止。"', 'say "Not finished. Please pause."',
    'done "树还没画完，缺少权限。"', 'done "I couldn’t finish the tree."',
])
def test_a_question_or_pause_takes_priority_even_with_queued_actions(monkeypatch, report):
    model, strokes, asked, state, _ = asyncio.run(_draw(monkeypatch, [
        FIRST + "\n" + report + "\n" + SECOND + "\n" + FINISH, SECOND + "\n" + FINISH,
    ], request=TREE, full_authority=True))
    assert len(model.calls) == 1 and not asked
    assert state == "stopped" and strokes == [drag_line(TRUNK)]


def test_denied_stroke_does_not_reenter_the_drawing(monkeypatch):
    model, strokes, asked, state, _ = asyncio.run(_draw(monkeypatch, [
        FIRST + "\n" + PARTIAL, SECOND + "\n" + FINISH,
    ], request=TREE, approve=False))
    assert len(model.calls) == len(asked) == 1 and not strokes and state == "stopped"


def test_a_single_stroke_can_finish_and_a_partial_report_cannot_exceed_the_budget(monkeypatch):
    lines, errors, calls = asyncio.run(scene(monkeypatch, TREE, [FIRST + '\ndone "已按你的要求画好。"'],
                                            images=[canvas(TRUNK)], max_turns=1))
    assert len(calls) == 1 and not errors and lines[-1] == 'done "已按你的要求画好。"'
    lines, errors, calls = asyncio.run(scene(monkeypatch, TREE, [FIRST + "\n" + PARTIAL, SECOND + "\n" + FINISH],
                                            images=[canvas(TRUNK)], max_turns=1))
    assert len(calls) == 1 and errors and lines == [drag_line(TRUNK)]


def test_replayed_or_empty_completions_share_the_original_ten_failure_limit(monkeypatch):
    start = FIRST + "\n" + PARTIAL
    refused = 'drag 120 85 120 155\ndone "完成"'
    retry = SECOND + "\n" + FINISH
    lines, errors, calls = asyncio.run(scene(
        monkeypatch, TREE, [start] + [refused] * 10 + [retry], max_turns=15, images=[canvas(TRUNK)]))
    assert errors and len(calls) == 11 and lines == [drag_line(TRUNK)]
    lines, errors, calls = asyncio.run(scene(
        monkeypatch, TREE, [start] + [refused] * 9 + [FIRST + "\n" + retry],
        max_turns=15, images=[canvas(TRUNK), canvas(TRUNK, CROWN)]))
    assert not errors and len(calls) == 11 and lines == [drag_line(TRUNK), drag_line(CROWN), FINISH]


def test_legacy_segments_are_not_suppressed_during_recovery(monkeypatch):
    _, strokes, asked, state, errors = asyncio.run(_draw(monkeypatch, [
        FIRST + "\n" + PARTIAL, REVERSE + "\n" + SECOND + "\n" + FINISH,
    ], request=TREE, capabilities=("draw",), full_authority=True))
    assert state == "done" and not errors and not asked
    assert strokes == [drag_line((a, b)) for path in (TRUNK, CROWN) for a, b in zip(path, path[1:])]


def test_ink_on_one_path_cannot_confirm_its_neighbour():
    branch = ((45, 105), (195, 105))
    # Only a small new branch is required if a stroke ends on an old one.
    shared = ((96, 85), (120, 85), (120, 155))
    for other in (CROWN, branch, shared):
        assert ink_visible(canvas(), canvas(TRUNK), [TRUNK, other]) is False
        assert ink_visible(canvas(), canvas(TRUNK, other), [TRUNK, other]) is True
    before, after = canvas(TRUNK), canvas(TRUNK, shared)
    after.seq = 1
    assert stroke_only_change(before, after, shared, earlier=(TRUNK,))


def test_only_the_missing_crown_is_retried_after_both_strokes_were_acknowledged(monkeypatch):
    lines, errors, calls = asyncio.run(scene(monkeypatch, TREE, [
        FIRST + "\n" + SECOND + "\n" + FINISH, FIRST + "\n" + SECOND + "\n" + FINISH,
    ], images=[canvas(TRUNK), canvas(TRUNK), canvas(TRUNK, CROWN)]))
    assert not errors and len(calls) == 2 and "missing" in calls[1].lower()
    assert lines == [drag_line(TRUNK), drag_line(CROWN), drag_line(CROWN), FINISH]


def test_refused_last_path_does_not_replay_the_first_one(monkeypatch):
    batch = FIRST + "\n" + SECOND + "\n" + FINISH
    model, strokes, asked, state, errors = asyncio.run(_draw(
        monkeypatch, [batch, batch], request=TREE, full_authority=True, error_on=2))
    assert state == "done" and not errors and not asked and len(model.calls) == 2
    assert strokes == [drag_line(TRUNK), drag_line(CROWN), drag_line(CROWN)]


def test_partial_ink_needs_only_the_missing_segment(monkeypatch):
    rest = ((120, 120), (120, 100), (120, 85))
    lines, errors, calls = asyncio.run(scene(monkeypatch, TREE, [
        FIRST + "\n" + FINISH, FIRST + "\npenpath 120 120 120 100 120 85\n" + SECOND + "\n" + FINISH,
    ], images=[canvas(TRUNK[:2]), canvas(TRUNK), canvas(TRUNK, CROWN)]))
    assert not errors and len(calls) == 2 and "partially visible strokes [1]" in calls[1]
    assert "no drawing tool" not in calls[1]
    assert lines == [drag_line(TRUNK), drag_line(rest), drag_line(CROWN), FINISH]


def test_uncomparable_final_view_cannot_use_old_ink_or_request_a_replay(monkeypatch):
    changed = Frame(picture([TRUNK, CROWN]), 240, 170, 0)
    lines, errors, calls = asyncio.run(scene(monkeypatch, TREE, [
        FIRST, SECOND + "\n" + FINISH, SECOND + "\n" + FINISH,
    ], images=[canvas(TRUNK), changed]))
    assert errors and len(calls) == 2
    assert lines == [drag_line(TRUNK), drag_line(CROWN)]


@pytest.mark.parametrize("late_geometry", [False, True])
def test_single_paint_grace_window_includes_the_last_stroke(monkeypatch, late_geometry):
    as_brain_host(monkeypatch, "macos")

    async def run():
        s = Session(Config(provider="fake", decider="fake", app_response_timeout_s=.2), FakeWS())
        await s.create(dict(mode="drive", drive_consent=True, modes=["drive"], platform="macos",
                            capabilities=["drag.path"]))
        try:
            b = s.brain()
            pen = b.executor.pen_progress
            before = s.ring.push(canvas())
            pen.record(TRUNK, before, before.seq)
            pen.record(CROWN, before, before.seq)
            first = s.ring.push(canvas(TRUNK))
            painted = canvas(TRUNK, CROWN)
            loop = asyncio.get_running_loop()
            loop.call_later(.02, s.ring.push, painted)
            if late_geometry:
                before.meta.update(scale=2, display=0)
                first.meta.update(before.meta)
                loop.call_later(.04, painted.meta.update, before.meta)
            await b._check_pen_ink()
            assert pen.checked and not pen.incomplete and pen.visible == {TRUNK, CROWN}
            assert not b.feedback
        finally:
            await s.close()

    asyncio.run(run())


def test_an_explicit_request_to_retrace_is_not_silently_deduplicated(monkeypatch):
    # Simulate a thicker brush on the requested second pass.
    thicker = ((123, 155), (123, 120), (123, 85))
    lines, errors, calls = asyncio.run(scene(monkeypatch, TREE + "，树干重复描一遍加粗", [
        FIRST + "\n" + PARTIAL, FIRST + "\n" + SECOND + "\n" + FINISH,
    ], images=[canvas(TRUNK), canvas(TRUNK, thicker), canvas(TRUNK, thicker, CROWN)]))
    assert len(calls) == 2 and not errors
    assert lines == [drag_line(TRUNK), drag_line(TRUNK), drag_line(CROWN), FINISH]
    assert not CanvasPolicy(TREE + "，不要重复描树干", "Freeform").retrace


def test_ordinary_followup_shading_is_not_deduplicated(monkeypatch):
    thicker = ((123, 155), (123, 120), (123, 85))
    lines, errors, calls = asyncio.run(scene(monkeypatch, TREE, [
        FIRST, FIRST + "\n" + SECOND + "\n" + FINISH,
    ], images=[canvas(TRUNK), canvas(TRUNK, thicker), canvas(TRUNK, thicker, CROWN)]))
    assert len(calls) == 2 and not errors
    assert lines == [drag_line(TRUNK), drag_line(TRUNK), drag_line(CROWN), FINISH]


def test_red_ring_requests_check_both_the_shape_and_the_colour(monkeypatch):
    request = "在当前画布上画个红圈"
    assert CanvasPolicy(request, "Photoshop").red_circle
    assert CanvasPolicy("在当前画布绘制红色圆圈", "Photoshop").red_circle
    assert not CanvasPolicy("用红色圈出重点", "Photoshop").red_circle
    for image in (view("outline", "blue"), view("square", "red")):
        lines, errors, calls = asyncio.run(scene(monkeypatch, request, [
            'drag 60 60 340 340\ndone "画好了"', 'done "画好了"',
        ], app="Photoshop", images=[image]))
        assert errors == ["drawing_mismatch"] and len(calls) == 2
        assert lines.count("drag 60 60 340 340") == 1
    _, errors, calls = asyncio.run(scene(monkeypatch, request, [
        'penellipse 60 60 340 340\ndone "画好了"',
    ], app="Photoshop", images=[view("outline")]))
    assert not errors and len(calls) == 1


@pytest.mark.parametrize("scenario", ["missing", "question", "question_only", "progress"])
def test_window_approval_and_frame_checks_also_cover_the_last_stroke(monkeypatch, scenario):
    as_brain_host(monkeypatch, "windows")

    async def run():
        pipe = Pipe()
        last = FIRST + "\n" + SECOND + "\n" + FINISH
        first = {"missing": last, "question": FIRST + '\ndone "只画了树干，树冠要画成什么形状？"',
                 "question_only": FIRST + '\nsay "树冠要画成什么形状？"',
                 "progress": FIRST + "\n" + PARTIAL}[scenario]
        model = FakeProvider(script=[first, last])
        model.supports_images = True
        job = asyncio.create_task(run_session(lambda: model, True, pipes=pipe))

        def observe(seq, *paths):
            pipe.inbox.put_nowait(HEADER.pack(1, 0.1 * seq, seq) + picture(paths))
            pipe.put("media.frame.meta", dict(seq=seq, width=240, height=170, display=0, windows=1))
            pipe.put("ax.elements", dict(table="v1", frame_seq=seq, frame=[240, 170],
                                         **({"unchanged": True} if seq > 1 else {"elements": []})))

        def acknowledge(cmd):
            pipe.put("computer.command.results", {"results": [{"cmd_id": cmd["cmd_id"], "ok": True, "at": 0.5}]})

        try:
            pipe.put("session.create", PAINT)
            pipe.sid = (await pipe.next("session.created"))["session"]
            observe(1)
            pipe.put("input.text.append", {"text": "在当前画布上画一棵树"})
            paths = (TRUNK, CROWN, CROWN) if scenario == "missing" else (TRUNK, CROWN)
            seq = 1
            for index, path in enumerate(paths):
                approval = await pipe.next("confirm.request")
                assert approval["operation"] == drag_line(path)
                pipe.put("confirm.reply", dict(confirm_id=approval["confirm_id"], approved=True))
                cmd, = (await pipe.next("computer.commands"))["cmds"]
                assert cmd["cmd_id"] == approval["cmd_id"] and cmd["line"] == drag_line(path)
                assert cmd["frame_seq"] == seq and cmd["mode"] == "background"
                acknowledge(cmd)
                seq += 1
                observe(seq, *((TRUNK, CROWN) if index == len(paths) - 1 else (TRUNK,)))
                if index == 0 and scenario.startswith("question"):
                    question = await pipe.next("task.question")
                    assert len(model.calls) == 1
                    pipe.put("task.answer", dict(task_id=question["task_id"], question_id=question["question_id"],
                                                 answer="三角形"))
                    seq += 1
                    observe(seq, TRUNK)
            final, = (await pipe.next("computer.commands"))["cmds"]
            assert final["line"] == FINISH
            acknowledge(final)
            while (update := await pipe.next("task.updated"))["state"] == "active":
                pass
            assert update["state"] == "done" and len(model.calls) == 2
        finally:
            pipe.inbox.put_nowait(None)
            await job

    asyncio.run(run())


@pytest.mark.parametrize("progress", [
    'say "树干画好了，接下来画树冠。"', 'say "我将继续绘制树冠。"',
    'done "已经画了树干，树冠还没加上。"', 'done "还剩树冠没画"',
    'done "I drew the trunk. The crown is still missing."',
    'done "I will now draw the crown."',
])
def test_remaining_details_resume_after_a_progress_only_turn(monkeypatch, progress):
    lines, errors, calls = asyncio.run(scene(monkeypatch, TREE, [
        FIRST, progress, REVERSE + "\n" + SECOND + "\n" + FINISH,
    ], images=[canvas(TRUNK), canvas(TRUNK, CROWN)]))
    assert not errors and len(calls) == 3
    assert [x for x in lines if x.startswith(("drag ", "done "))] == [
        drag_line(TRUNK), drag_line(CROWN), FINISH]


@pytest.mark.parametrize("text", ["小猪已经画好了，只差尾巴。", "还剩两笔。", "The ears are not drawn yet."])
def test_remaining_strokes_are_not_completion(text):
    from freefall.server.pen import unfinished_drawing
    assert unfinished_drawing(text)


@pytest.mark.parametrize("text", ["两只差不多大的小猪都画好了。", "还剩0笔。", "完成了整棵树。", "树干和树冠都画好了，没有缺失。", "The drawing is finished."])
def test_completed_progress_is_not_retried(text):
    from freefall.server.pen import unfinished_drawing
    assert not unfinished_drawing(text)


def test_mac_whole_figure_recovers_handwritten_strokes_before_execution(monkeypatch):
    script = legacy_pen(TRUNK) + "\n" + legacy_pen(CROWN).replace("hold mouse", "hold mouse left")
    lines, errors, calls = asyncio.run(scene(
        monkeypatch, "打开无边际画一只小猪。", [script, FINISH],
        images=[canvas(TRUNK), canvas(TRUNK, CROWN)]))
    assert not errors and len(calls) == 2
    assert lines == [drag_line(TRUNK), drag_line(CROWN), FINISH]


@pytest.mark.parametrize("failure", ["stale_target", "canvas_changed"])
def test_mac_batch_rechecks_each_stroke_and_never_replays_visible_ink(monkeypatch, failure):
    script = legacy_pen(TRUNK) + "\n" + legacy_pen(CROWN) + "\n" + FINISH
    lines, errors, calls = asyncio.run(scene(
        monkeypatch, TREE, [script, script], canvas="freeform", fail=2, failure=failure,
        images=[canvas(TRUNK), canvas(TRUNK, CROWN)]))
    if failure == "canvas_changed":
        assert errors == ["canvas_changed"] and len(calls) == 1
        assert lines == [drag_line(TRUNK), drag_line(CROWN)]
    else:
        assert not errors and len(calls) == 2
        assert lines == [drag_line(TRUNK), drag_line(CROWN), drag_line(CROWN), FINISH]


def test_mac_partial_stream_cannot_put_the_pen_down_or_publish_done(monkeypatch):
    malformed = FIRST + "\nmove 10 10\nhold mouse\nmove 90 30\n" + FINISH
    lines, errors, calls = asyncio.run(scene(
        monkeypatch, TREE, [malformed, FIRST + "\n" + SECOND + "\n" + FINISH],
        images=[canvas(TRUNK), canvas(TRUNK, CROWN)]))
    assert not errors and len(calls) == 2
    assert lines == [drag_line(TRUNK), drag_line(CROWN), FINISH]
