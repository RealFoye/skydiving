"""37e regression scenes. Generated frames and a fake drive client only."""
import asyncio
import math
from io import BytesIO

import pytest
from PIL import Image, ImageDraw

from brain_host import as_brain_host
from freefall.brain.workflow import native_drawing
from freefall.commands import LineParser, Rejected
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server.pen import CanvasPolicy, ink_visible, red_circle_visible
from freefall.server.session import HEADER, Session
from freefall.types import Frame
from test_protocol_spec import FakeWS, client_says


TREE = "在当前无边记看板上画一棵树，不要改动其他看板"
CIRCLE = "现在已有白色空白画布，请在当前画布上画红色圆形，不要切换或修改其他文档"
BOX = ((60, 60), (340, 340))


def view(shape="", color="red", box=BOX, seq=2, *, stroke=4):
    canvas = Image.new("RGB", (400, 400), "white")
    tool = ImageDraw.Draw(canvas)
    if shape == "disk":
        tool.ellipse(box, fill=color)
    if shape == "outline":
        tool.ellipse(box, outline=color, width=stroke)
    if shape == "wrong_fill":
        tool.ellipse(box, outline=color, width=stroke, fill="pink")
    if shape == "arc":
        tool.arc(box, start=15, end=345, fill=color, width=stroke)
    if shape == "dots":
        for index in range(32):
            angle = math.tau * index / 32
            x, y = 200 + round(140 * math.cos(angle)), 200 + round(140 * math.sin(angle))
            tool.ellipse((x-2, y-2, x+2, y+2), fill=color)
    if shape == "square":
        tool.rectangle(box, fill=color)
    buf = BytesIO()
    canvas.save(buf, "JPEG", quality=88)
    return Frame(buf.getvalue(), 400, 400, 0, seq=seq)


def test_current_canvas_and_colored_subject_enter_drawing_mode():
    for request in (TREE, CIRCLE, "画红圆", "在无边记画棵树", "Draw a red circle on this canvas"):
        assert native_drawing(request)
    for request in ("不要画红色圆形", "发消息说“画棵树”", "只需插入图片 PNG", "Don't draw a red circle"):
        assert not native_drawing(request)


@pytest.mark.parametrize("space", ["pixels", "norm1000"])
def test_smooth_ellipse_and_straight_pen_lines_stay_strokes(space):
    parser = LineParser(width=400, height=400, native_pen=True, space=space, stroke_midpoint=True)
    ellipse, straight, ordinary = parser.feed("penellipse 20 30 220 330\npenpath 50 10 150 70\ndrag 50 10 150 70\n")
    assert 24 <= len(ellipse.pen_path) <= 200 and ellipse.pen_path[0] == ellipse.pen_path[-1]
    assert len(straight.pen_path) == 3 and not ordinary.pen_path
    assert all(0 <= x < 400 and 0 <= y < 400 for x, y in ellipse.pen_path)
    for bad in ("20 20 10 10", "20 30 10", "20 20 5000 5500", "10 20 40 50 60 70", "1 1 3 4 click 1 1"):
        assert isinstance(parser.feed("penellipse " + bad + "\n")[0], Rejected)
    assert not LineParser(width=400, height=400).feed("penellipse 10 20 40 50\n")


def test_ink_needs_change_along_the_actual_path_not_just_inside_its_bounds():
    assert ink_visible(view(), view("square", box=((70, 230), (100, 260))), [BOX]) is False


def test_red_circle_needs_shape_color_position_and_new_content():
    before = view(seq=1)
    assert red_circle_visible(before, view("disk"), BOX, filled=True)
    assert red_circle_visible(before, view("outline"), BOX)
    assert not red_circle_visible(before, view("outline"), BOX, filled=True)
    assert red_circle_visible(before, view("disk", seq=1), BOX) is None
    assert red_circle_visible(before, None, BOX) is None
    assert not red_circle_visible(view("disk", seq=1), view("disk"), BOX)
    for image in (view("square"), view("disk", "pink"), view("disk", "magenta"),
                  view("disk", "blue"), view("disk", box=((8, 8), (42, 42))),
                  view("disk", box=((60, 60), (340, 240)))):
        assert not red_circle_visible(before, image, BOX)


async def scene(monkeypatch, request, script, *, app="Freeform", images=(), fail=None, max_turns=8, switches=False,
                canvas=None, failure="stale_target"):
    as_brain_host(monkeypatch, "macos")
    ws = FakeWS()
    s = Session(Config(provider="offline-test", decider="fake", max_turns=max_turns,
                       app_response_timeout_s=.02), ws)
    caps = ["draw", "drag.path"] + (["canvas.identity"] if canvas is not None else [])
    await s.create(dict(client="Skydiving.app/0.1.0-alpha", mode="drive", drive_consent=True, modes=["drive"],
                        platform="macos", capabilities=caps, full_authority=True))
    assert ws.queue.get_nowait()["type"] == "session.created"
    assert ws.queue.get_nowait()["data"]["label"] == "Listening"
    s.state["frontmost_app"] = app
    model = FakeProvider(script=script)
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: model)
    current, seq, lines = view(), 1, []
    frames = iter(images)
    s.media(HEADER.pack(1, .5, seq) + current.jpeg)
    try:
        started = await s.start(request, user=True)
        assert started.get("canvas_target") == (canvas or None)
        async with asyncio.timeout(8):
            while True:
                event = await ws.queue.get()
                data = event["data"]
                if event["type"] == "computer.commands":
                    for cmd in data["cmds"]:
                        line = cmd["line"]
                        lines.append(line)
                        reply = dict(cmd_id=cmd["cmd_id"], ok=True, at=1.0)
                        if len(lines) == fail:
                            reply.update(ok=False, error=failure)
                        elif switches and line.startswith("open "):
                            s.state["frontmost_app"] = line.split('"')[1]
                            current = view("square", "blue") if "Safari" in line else view()
                        elif line.startswith("drag "):
                            current = next(frames, current)
                        await client_says(s, "computer.command.results", [], results=[reply])
                        seq += 1
                        # Deliberately no yield between the ACK and image.
                        s.media(HEADER.pack(1, .5, seq) + current.jpeg)
                if data.get("label") == "Listening":
                    break
            await s.job
    finally:
        await s.close()
    errors = [e["data"]["code"] for e in ws.text if e["type"] == "error"]
    assert all("canvas_target" not in e["data"] for e in ws.text
               if e["type"] == "task.updated" and e["data"]["state"] != "active")
    return lines, errors, [call["messages"][-1].content for call in model.calls]


@pytest.mark.parametrize(("request_text", "app", "canvas"), [
    (TREE, "无边记", "freeform"), (CIRCLE, "Adobe Photoshop 2026", "photoshop"),
])
def test_known_document_change_stops_before_the_second_action(monkeypatch, request_text, app, canvas):
    lines, errors, calls = asyncio.run(scene(
        monkeypatch, request_text, ["click 80 90\npenpath 70 70 250 250", 'done "画好了"'],
        app=app, canvas=canvas, fail=1, failure="canvas_changed"))
    assert lines == ["click 80 90"] and errors == ["canvas_changed"]
    assert len(calls) == 1


def test_regular_drawing_has_no_current_document_pin(monkeypatch):
    asyncio.run(scene(monkeypatch, "在无边记画棵树", ['say "在哪一页？"'], canvas=""))


def test_do_not_reopen_the_current_board(monkeypatch):
    lines, _, _ = asyncio.run(scene(monkeypatch, TREE, ['open "Freeform"', 'say "在哪一页？"']))
    assert not any(line.startswith("open ") for line in lines)


@pytest.mark.parametrize("stroke", [1, 2, 4, 8])
def test_explicit_hollow_circle_preserves_the_center_even_after_jpeg_compression(stroke):
    before = view(seq=1)
    assert red_circle_visible(before, view("outline", stroke=stroke), BOX, hollow=True)
    assert not red_circle_visible(before, view("disk"), BOX, hollow=True)
    assert not red_circle_visible(before, view("wrong_fill", stroke=stroke), BOX, hollow=True)


def test_no_disconnected_dots_open_arcs_or_pink_and_orange_fills():
    before = view(seq=1)
    for image in [view("dots"), view("arc"), view("disk", "salmon"), view("disk", "orangered")]:
        assert not red_circle_visible(before, image, BOX)


@pytest.mark.parametrize("size", [80, 280, 600])
def test_actual_ellipse_path_keeps_a_thin_outline_on_a_compressed_frame(size):
    width = size + 50
    parser = LineParser(width=width, height=width, native_pen=True, stroke_midpoint=True)
    cmd, = parser.feed(f"penellipse 25 25 {size + 25} {size + 25}\n")
    canvas = Image.new("RGB", (width, width), "white")

    def captured(index):
        buf = BytesIO()
        canvas.save(buf, "JPEG", quality=70)
        return Frame(buf.getvalue(), width, width, 0, seq=index)

    before = captured(1)
    ImageDraw.Draw(canvas).line(cmd.pen_path, fill="red", width=2, joint="curve")
    assert red_circle_visible(before, captured(2), cmd.pen_path, hollow=True)
    assert not red_circle_visible(before, captured(2), cmd.pen_path, filled=True)


@pytest.mark.parametrize("task", [
    "画个红色空心圆", "在当前画布上画一个红色圆形，不要填充", "Draw a hollow red circle",
    "Draw a red circle with no fill", "Draw a red circle, don't fill it",
])
def test_outline_request_does_not_demand_fill(task):
    policy = CanvasPolicy(task, "Photoshop")
    assert policy.red_circle and policy.hollow and not policy.filled
    assert CanvasPolicy("画一个红色实心圆", "Photoshop").filled


def test_hollow_request_never_gets_a_fill_retry(monkeypatch):
    lines, errors, calls = asyncio.run(scene(
        monkeypatch, CIRCLE.replace("红色圆形", "红色空心圆"),
        ['drag 60 60 340 340\ndone "已画空心圆"', 'done "画好了"'],
        app="Photoshop", images=[view("disk")]))
    assert errors == ["drawing_mismatch"] and "a red stroke with no fill" in calls[-1]
    assert lines.count("drag 60 60 340 340") == 1


def test_wrong_shape_or_color_cannot_be_verified_by_a_positive_model(monkeypatch):
    lines, errors, calls = asyncio.run(scene(
        monkeypatch, CIRCLE, ['drag 60 60 340 340\ndone "已画圆"', 'done "画好了"'],
        app="Adobe Photoshop 2026", images=[view("square", "pink")]))
    assert errors == ["drawing_mismatch"] and len(calls) == 2
    assert "did not produce a red circle" in calls[-1] and lines.count("drag 60 60 340 340") == 1


def test_corrected_shape_gets_checked_on_the_new_frame(monkeypatch):
    _, errors, calls = asyncio.run(scene(
        monkeypatch, CIRCLE, ['drag 60 60 340 340\ndone "完成"', 'press cmd+z',
                              'drag 60 60 340 340\ndone "已更正"'],
        app="Photoshop", images=[view("square", "pink"), view("disk")]))
    assert not errors and len(calls) == 3


def test_drawing_blocks_capture_chord_and_releases_split_modifiers(monkeypatch):
    lines, errors, calls = asyncio.run(scene(monkeypatch, TREE, [
        "hold shift\nhold cmd\npress 5", 'penpath 60 60 340 340\ndone "完成"'], images=[view("disk")]))
    assert not errors and "press 5" not in lines
    assert {"release cmd", "release shift"} <= set(lines)
    assert "screenshot shortcut" in calls[1] and "user interrupted" not in calls[1]
    assert "drag 60 60 200 200 340 340" in lines


@pytest.mark.parametrize("bad", ['open "TextEdit"', "press cmd+n", "press cmd+shift+5", "press control+tab"])
def test_current_board_constraints_apply_even_with_full_authority(monkeypatch, bad):
    lines, _, calls = asyncio.run(scene(monkeypatch, TREE, [bad, 'say "请确认画布？"']))
    assert bad not in lines and len(calls) == 2


def test_stale_drag_releases_shift_before_the_next_turn(monkeypatch):
    lines, _, calls = asyncio.run(scene(monkeypatch, TREE, ["hold shift\ndrag 10 10 50 60", 'say "继续吗？"'], fail=2))
    assert lines[:3] == ["hold shift", "drag 10 10 50 60", "release shift"]
    assert "stale_target" in calls[1] and "user interrupted" not in calls[1]


def test_alternating_open_only_turns_explain_the_block(monkeypatch):
    _, errors, calls = asyncio.run(scene(
        monkeypatch, "画一棵树", ['open "Freeform"', 'open "Safari"'] * 6, max_turns=12, switches=True))
    assert errors == ["app_switch_loop"] and len(calls) == 10
    assert "Repeated app switching" in calls[-1]


def test_switch_warning_does_not_spend_the_37e_recovery_budget(monkeypatch):
    script = ['open "Safari"', 'open "Freeform"'] * 3 + ['penpath 60 60 340 340\ndone "完成"']
    lines, errors, calls = asyncio.run(scene(
        monkeypatch, "画一棵树", script, images=[view("disk")], switches=True))
    assert not errors and len(calls) == 7 and "Repeated app switching" in calls[4]
    assert "drag 60 60 200 200 340 340" in lines


def test_unchanged_screen_still_uses_the_original_five_turn_guard(monkeypatch):
    _, errors, calls = asyncio.run(scene(monkeypatch, "画一棵树", ['open "Freeform"', 'open "Safari"'] * 4))
    assert errors == ["stuck"] and len(calls) == 5
