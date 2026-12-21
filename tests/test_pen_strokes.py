"""Pen strokes drawn in an app, the way the open-source desktop agents do it.

One `penpath` line is one `drag` with the whole polyline, which the client
draws in one go. The brain checks a stroke once before sending it (drive mode,
the same app in front, the same screen geometry) and looks for ink after the
turn. Time spent writing strokes, and ink or toolbar changes on the canvas,
never cut a drawing short. Offline only: fake sessions, no real input.
"""
import asyncio
from io import BytesIO
from unittest.mock import AsyncMock

import pytest
from PIL import Image, ImageDraw

from freefall.act.events import HeldState, plan_events, release_all
from freefall.act.mapping import Mapping
from freefall.commands import MAX_DRAG_POINTS, MAX_PEN_PATHS, Command, LineParser, Rejected, parse_line
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server.pen import ink_visible
from freefall.server.session import HEADER, Session
from freefall.types import Frame
from brain_host import as_brain_host
from test_protocol_spec import FakeWS, client_says

# A closed outline, two eyes, a snout and two nostrils.
PIG_PATHS = (
    ((67, 54), (53, 20), (85, 32), (101, 28), (136, 28), (155, 33), (186, 20), (172, 54),
     (189, 75), (192, 105), (182, 126), (158, 143), (120, 151), (80, 143), (58, 126),
     (48, 105), (51, 75), (67, 54)),
    ((92, 72), (89, 77), (93, 81), (96, 76), (92, 72)),
    ((148, 72), (145, 77), (149, 81), (152, 76), (148, 72)),
    ((85, 109), (92, 98), (120, 93), (148, 98), (155, 109), (148, 121), (120, 126), (92, 121), (85, 109)),
    ((106, 105), (106, 114)), ((134, 105), (134, 114)),
)
PIG = "\n".join("penpath " + " ".join(f"{x} {y}" for x, y in path) for path in PIG_PATHS)


def drag_line(path):
    return "drag " + " ".join(f"{x} {y}" for x, y in path)


def picture(paths=(), size=(240, 170)):
    canvas = Image.new("RGB", size, "white")
    ink = ImageDraw.Draw(canvas)
    for path in paths:
        ink.line(path, width=3, fill="black")
    buf = BytesIO()
    canvas.save(buf, "JPEG")
    return buf.getvalue()


@pytest.mark.parametrize("space", ["pixels", "norm1000"])
def test_a_penpath_is_one_drag_along_every_point(space):
    path = "penpath 10 10 60 42 15 90\n"
    assert not any(isinstance(c, Command) for c in LineParser().feed(path))  # only for a drawing
    p = LineParser(width=128, height=96, space=space, native_pen=True)
    assert p.feed(path[:13]) == []
    cmd, = p.feed(path[13:])
    assert cmd.verb == "drag" and len(cmd.pen_path) == 3
    assert cmd.args["points"] == list(cmd.pen_path)
    assert cmd.raw == drag_line(cmd.pen_path)
    held = HeldState()
    kinds = [e.kind for e in plan_events(cmd, Mapping(128, 96, 0, 0, 128, 96), held) if e.kind != "sleep"]
    assert kinds[:2] == ["mouse_move", "mouse_down"] and kinds[-1] == "mouse_up"
    assert kinds.count("mouse_down") == kinds.count("mouse_up") == 1
    assert kinds.count("mouse_drag") >= len(cmd.pen_path) - 1
    assert release_all(held) == []  # the button is up when the stroke ends
    too_many = "penpath" + " 1 1" * (MAX_DRAG_POINTS + 1)
    for line in ["penpath 1 1 4", "penpath 1 1 5000 5000", "penpath 0 0 10 10 click 5 5", too_many]:
        outcome = p.feed(line + "\n")
        assert len(outcome) == 1 and isinstance(outcome[0], Rejected)
    assert len(p.feed("penpath" + " 1 1" * MAX_DRAG_POINTS + "\n")) == 1  # a long curve is fine
    for _ in range(MAX_PEN_PATHS - 2):
        assert len(p.feed(path)) == 1
    assert isinstance(p.feed(path)[0], Rejected)  # a whole figure a turn, not unlimited


def test_a_client_without_whole_strokes_gets_one_straight_drag_per_segment():
    cmds = LineParser(width=128, height=96, native_pen=True, path_drag=False).feed("penpath 10 10 60 42 15 90\n")
    assert [c.raw for c in cmds] == ["drag 10 10 60 42", "drag 60 42 15 90"]
    assert cmds[0].pen_path is cmds[1].pen_path == ((10, 10), (60, 42), (15, 90))


def test_a_drag_line_keeps_two_points_or_takes_a_polyline():
    assert parse_line("drag 1 2 3 4", width=10, height=10).args == {"x1": 1, "y1": 2, "x2": 3, "y2": 4}
    many = parse_line("drag 1 2 3 4 5 6", width=10, height=10)
    assert many.args["points"] == [(1, 2), (3, 4), (5, 6)] and (many.args["x2"], many.args["y2"]) == (5, 6)
    assert isinstance(parse_line("drag 1 2 3 4 5", width=10, height=10), Rejected)
    assert isinstance(parse_line("drag 1 2 3 40 5 6", width=10, height=10), Rejected)


def test_ink_visible_looks_near_the_strokes_only():
    before = Frame(picture(), 240, 170, 0.0)
    drawn = Frame(picture(PIG_PATHS[:1]), 240, 170, 1.0)
    assert ink_visible(before, drawn, PIG_PATHS[:1]) is True
    assert ink_visible(before, Frame(picture(), 240, 170, 1.0), PIG_PATHS[:1]) is False
    elsewhere = Frame(picture([((200, 150), (230, 160))]), 240, 170, 1.0)
    assert ink_visible(before, elsewhere, [((10, 10), (30, 12))]) is False
    assert ink_visible(before, Frame(picture(size=(200, 170)), 200, 170, 1.0), PIG_PATHS[:1]) is None
    assert ink_visible(None, drawn, PIG_PATHS[:1]) is None


@pytest.mark.parametrize("change", [None, "old_frame", "ink_nearby", "app", "geometry", "background"])
def test_a_stroke_is_checked_once_for_app_and_screen_not_for_time_or_ink(monkeypatch, change):
    as_brain_host(monkeypatch, "macos")

    async def run():
        s = Session(Config(provider="fake", decider="fake"), FakeWS())
        await s.create(dict(mode="drive", drive_consent=True, modes=["drive"], platform="macos",
                            capabilities=["drag.path"]))
        s.state["frontmost_app"] = "Freeform"
        sink = s.brain().executor
        # The planner's frame may be old: a slow model takes many seconds.
        age = 60 if change == "old_frame" else 0
        planned = s.ring.push(Frame(picture(), 240, 170, s.clock.now() - age, meta={"scale": 2.0}))
        s.request = AsyncMock(return_value={"ok": True})
        first, second = LineParser(width=240, height=170, native_pen=True).feed(PIG + "\n")[:2]
        s.cmd_id = "c_000000000001"
        try:
            assert not (await sink.execute(first, planned)).error
            # The first stroke's ink, the app's own toolbar changes: none of it matters.
            s.ring.push(Frame(picture(PIG_PATHS[:1] if change != "ink_nearby" else PIG_PATHS[:2]), 240, 170,
                              s.clock.now(), meta={"scale": 1.0 if change == "geometry" else 2.0}))
            if change == "app":
                s.state["frontmost_app"] = "Finder"
            if change == "background":
                s.mode = "background"
            expected = {"app": "pen_target_changed", "geometry": "stale_target",
                        "background": "mode_unavailable"}.get(change)
            assert (await sink.execute(second, planned)).error == expected
            sent = [call.kwargs["cmds"][0]["line"] for call in s.request.await_args_list]
            assert sent == [first.raw] + ([second.raw] if expected is None else [])
            assert sink.pen_progress.strokes == (1 if expected else 2)
        finally:
            await s.close()
    asyncio.run(run())


async def _draw(monkeypatch, scripts, *, ink=True, ink_after_click=False, approve=True, error_on=None,
                full_authority=False, swift=False,
                capabilities=("draw", "drag.path"), request="在无边记里用画笔画一只小猪"):
    """Run one drawing task against a fake client that inks each stroke it is sent."""
    as_brain_host(monkeypatch, "macos")
    ws = FakeWS()
    s = Session(Config(provider="offline-test", decider="fake", app_response_timeout_s=0.05), ws)
    await s.create(dict(mode="drive", drive_consent=True, modes=["drive"], platform="macos",
                        capabilities=list(capabilities), full_authority=full_authority,
                        **({"client": "Skydiving.app/0.1.0-alpha"} if swift else {})))
    s.state["frontmost_app"] = "Freeform"
    provider = FakeProvider(script=scripts)
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: provider)
    drawn, seq = [], 0

    def capture():
        nonlocal seq
        seq += 1
        s.media(HEADER.pack(1, 0.5, seq) + picture(drawn))

    capture()
    sent, lines, asked = [], [], []
    clicked = False
    await s.start(request, user=True)
    try:
        async with asyncio.timeout(10):
            while True:
                ev = await ws.queue.get()
                d = ev["data"]
                if ev["type"] == "confirm.request":
                    asked.append(d["summary"])
                    await client_says(s, "confirm.reply", sent, confirm_id=d["confirm_id"], approved=approve)
                if ev["type"] == "computer.commands":
                    for cmd in d["cmds"]:
                        line = cmd["line"]
                        lines.append(line)
                        reply = dict(cmd_id=cmd["cmd_id"], ok=True, at=1.0)
                        if error_on is not None and len(lines) == error_on:
                            reply.update(ok=False, error="stale_target")
                        elif line.startswith("click "):
                            clicked = True
                        elif line.startswith("drag ") and (ink or ink_after_click and clicked):
                            numbers = [int(n) for n in line.split()[1:]]
                            drawn.append(list(zip(numbers[::2], numbers[1::2])))
                        await client_says(s, "computer.command.results", sent, results=[reply])
                        capture()
                if d.get("label") == "Listening" and (lines or asked):
                    break
            await s.job
    finally:
        await s.close()
    updates = [ev["data"] for ev in ws.text if ev["type"] == "task.updated"]
    failures = [ev["data"]["code"] for ev in ws.text if ev["type"] == "error"]
    strokes = [line for line in lines if line.startswith(("drag ", "click ", "move ", "hold ", "release "))]
    return provider, strokes, asked, updates[-1]["state"], failures


def test_a_whole_figure_is_drawn_in_one_turn_with_one_yes(monkeypatch):
    async def run():
        provider, lines, asked, state, failures = await _draw(monkeypatch, [PIG + '\ndone "画好了"'])
        assert lines == [drag_line(path) for path in PIG_PATHS]  # one line per stroke, every point in it
        assert len(asked) == 1 and asked[0].startswith("画图")  # one yes covers the drawing
        assert len(provider.calls) == 1
        assert state == "done" and failures == []
        prompt = provider.calls[0]["messages"][0].content
        assert "penpath X1" in prompt and "ONE turn" in prompt and "无边记" in prompt
    asyncio.run(run())


def test_full_authority_draws_without_asking(monkeypatch):
    async def run():
        _, lines, asked, state, _ = await _draw(monkeypatch, [PIG + '\ndone "画好了"'], full_authority=True)
        assert asked == [] and len(lines) == len(PIG_PATHS) and state == "done"
    asyncio.run(run())


def test_strokes_that_leave_no_ink_ask_the_planner_to_select_the_pen(monkeypatch):
    async def run():
        # The pen is selected only by the click on the second turn.
        provider, lines, _, state, _ = await _draw(
            monkeypatch, [PIG + '\ndone "画好了"', "click 30 30\n" + PIG + '\ndone "画好了"'],
            ink=False, ink_after_click=True, full_authority=True)
        assert len(provider.calls) == 2  # the first done is not taken: nothing changed on the canvas
        assert "no drawing tool was active" in provider.calls[1]["messages"][-1].content
        assert lines.count(drag_line(PIG_PATHS[0])) == 2
        assert state == "done"
    asyncio.run(run())


def test_a_refused_stroke_goes_back_to_the_planner_instead_of_ending_the_drawing(monkeypatch):
    async def run():
        provider, lines, _, state, failures = await _draw(
            monkeypatch, [PIG + '\ndone "画好了"', PIG + '\ndone "画好了"'], error_on=1, full_authority=True)
        assert len(provider.calls) == 2
        assert "did not run (stale_target)" in provider.calls[1]["messages"][-1].content
        assert "drawing_interrupted" not in failures
        assert state == "done"
    asyncio.run(run())


def test_a_progress_report_continues_the_drawing_and_a_question_hands_back(monkeypatch):
    async def run():
        provider, lines, _, state, _ = await _draw(
            monkeypatch, ["\n".join(PIG.splitlines()[:3]) + '\nsay "还没画完，先画了轮廓。"',
                          "\n".join(PIG.splitlines()[3:]) + '\ndone "画好了"'], full_authority=True)
        assert len(provider.calls) == 2 and "pen strokes so far" in provider.calls[1]["messages"][-1].content
        assert len(lines) == len(PIG_PATHS) and state == "done"
        provider, _, _, state, _ = await _draw(
            monkeypatch, [PIG.splitlines()[0] + '\nsay "还没画完，要继续吗？"'], full_authority=True)
        assert len(provider.calls) == 1  # a real question goes to the user
    asyncio.run(run())


def test_an_old_client_draws_each_segment_as_a_straight_drag(monkeypatch):
    async def run():
        _, lines, _, state, _ = await _draw(monkeypatch, [PIG.splitlines()[1] + '\ndone "画好了"'],
                                            capabilities=("draw",), full_authority=True)
        path = PIG_PATHS[1]
        assert lines == [f"drag {a[0]} {a[1]} {b[0]} {b[1]}" for a, b in zip(path, path[1:])]
        assert state == "done"
    asyncio.run(run())


def legacy_pen(path):
    first, *rest = path
    return "\n".join([f"move {first[0]} {first[1]}", "hold mouse",
                      *(f"move {x} {y}" for x, y in rest), "release mouse"])


RAW_PIG = "\n".join(legacy_pen(path) for path in PIG_PATHS)


@pytest.mark.parametrize("full", [False, True])
def test_swift_app_plans_all_six_pig_strokes_together_and_then_reviews(monkeypatch, full):
    model, lines, asked, state, failures = asyncio.run(_draw(
        monkeypatch, [RAW_PIG, 'done "猪画好了"'], swift=True, full_authority=full))
    assert len(lines) == 6 and all(line.startswith("drag ") for line in lines)
    for line, path in zip(lines, PIG_PATHS, strict=True):
        coords = [int(x) for x in line.split()[1:]]
        actual = list(zip(coords[::2], coords[1::2]))
        assert actual == (list(path) if len(path) > 2 else [path[0], (path[0][0], 109), path[-1]])
    assert state == "done" and not failures and len(asked) == (0 if full else 1)
    assert len(model.calls) == 2
    prompt = model.calls[0]["messages"][0].content
    assert "penpath X1" in prompt and "ONE turn" in prompt
    assert "hold mouse [" not in prompt and "one stroke per line" in prompt


def test_denied_mac_batch_never_posts_a_vertex(monkeypatch):
    _, lines, asked, state, _ = asyncio.run(_draw(monkeypatch, [RAW_PIG], swift=True, approve=False))
    assert not lines and len(asked) == 1 and state == "stopped"


def batch_parser(**kwargs):
    return LineParser(width=800, height=600, native_pen=True, stroke_midpoint=True, batch_pen=True, **kwargs)


@pytest.mark.parametrize("space", ["pixels", "norm1000"])
def test_streaming_batches_preserve_vertices_and_do_not_post_partial_paths(space):
    first = ((530, 420), (525, 390), (530, 360), (545, 337), (565, 322), (590, 316),
             (615, 320), (637, 333), (653, 355), (662, 385))
    second = ((550, 320), (570, 300), (600, 290), (640, 290), (680, 300), (710, 320),
              (730, 350), (740, 390), (735, 430), (720, 460), (690, 480), (650, 490),
              (610, 490), (570, 480), (540, 460), (525, 430))
    raw = legacy_pen(first) + "\n" + legacy_pen(second) + "\n"
    parser = batch_parser(space=space)
    for token in raw:
        assert parser.feed(token) == []
    strokes = parser.flush()
    assert len(strokes) == 2
    for cmd, path in zip(strokes, (first, second), strict=True):
        expected, = LineParser(width=800, height=600, native_pen=True, space=space).feed(
            drag_line(path).replace("drag ", "penpath ") + "\n")
        assert cmd.pen_path == expected.pen_path and cmd.raw == expected.raw


@pytest.mark.parametrize("bad", [
    "move 2 4\nhold mouse\nmove 10 10", "hold mouse\nmove 5 3\nrelease mouse",
    "move 2 4\nhold mouse right\nmove 10 10\nrelease mouse",
    "move 2 4\nhold mouse\nmove 10 10\nclick 5 6\nrelease mouse",
    "move 2 4\nhold mouse\nmove 10 10 50 50\nrelease mouse",
    "move 2 4\nhold mouse\nmove 900 60\nrelease mouse",
    "move 2 4\nhold mouse\n" + "move 10 10\n" * MAX_DRAG_POINTS + "release mouse",
    "penpath 1 1 40 40\n" * MAX_PEN_PATHS,
])
def test_malformed_batch_cannot_leak_earlier_strokes_or_done(bad):
    p = batch_parser()
    rejected, = p.feed('penpath 2 3 45 67\n' + bad + '\ndone "incorrect"\n') + p.flush()
    assert isinstance(rejected, Rejected)


def test_only_the_native_whole_stroke_mode_coalesces_mouse_input():
    for p in [LineParser(), LineParser(native_pen=True), LineParser(batch_pen=True),
              LineParser(native_pen=True, path_drag=False, stroke_midpoint=True, batch_pen=True)]:
        assert [c.verb for c in p.feed("move 1 2\nhold mouse\nmove 5 6\nrelease mouse\n")] == [
            "move", "hold", "move", "release"]
    parser = batch_parser()
    click, drag = parser.feed("click 3 4\ndrag 10 20 30 40\n")
    assert click.verb == "click" and drag.verb == "drag" and not drag.pen_path


# The successful edges of the two outlines from the 09:37 Freeform run.
FACE_EDGES = ((470, 300), (500, 260), (560, 230), (650, 220), (730, 240), (780, 280),
              (800, 350), (780, 420), (730, 460), (650, 480), (560, 470), (490, 440),
              (455, 390), (450, 340), (470, 300))
NOSE_EDGES = ((580, 360), (595, 345), (650, 345), (670, 360), (670, 385), (650, 400),
              (595, 400), (580, 385), (580, 360))


def edges(points):
    return "".join(drag_line((a, b)) + "\n" for a, b in zip(points, points[1:]))


@pytest.mark.parametrize("space", ["pixels", "norm1000"])
def test_segmented_round_outlines_are_two_smooth_closed_strokes(space):
    parser = LineParser(width=1000, height=650, native_pen=True, stroke_midpoint=True,
                        batch_pen=True, space=space)
    for char in edges(FACE_EDGES) + edges(NOSE_EDGES):
        assert parser.feed(char) == []
    face, nose = parser.flush()
    for stroke, box in [(face, "450 220 800 480"), (nose, "580 345 670 400")]:
        expected, = LineParser(width=1000, height=650, native_pen=True, space=space).feed("penellipse " + box + "\n")
        assert stroke.raw == expected.raw and stroke.pen_path == expected.pen_path
        assert 40 <= len(stroke.pen_path) <= MAX_DRAG_POINTS
        assert stroke.pen_path[0] == stroke.pen_path[-1]


@pytest.mark.parametrize("path", [
    ((80, 95), (90, 35), (120, 80), (80, 95)),
    ((5, 5), (40, 5), (40, 40), (5, 40), (5, 5)),
    ((5, 5), (25, 5), (40, 5), (40, 20), (40, 40), (20, 40), (5, 40), (5, 20), (5, 5)),
    NOSE_EDGES[:-1], NOSE_EDGES[:4] + ((620, 372),) + NOSE_EDGES[5:],
])
def test_joined_edges_preserve_corners_and_open_paths(path):
    p = batch_parser()
    cmd, = p.feed(edges(path)) + p.flush()
    assert cmd.pen_path == path


def test_segment_boundaries_and_invalid_tail_cannot_join_across_actions():
    p = batch_parser()
    cmds = p.feed("drag 1 1 2 2\nwait 50\ndrag 2 2 3 3\ndrag 3 3 7 7\n") + p.flush()
    assert [c.verb for c in cmds] == ["drag", "wait", "drag", "drag"]
    assert all(not c.pen_path for c in cmds)
    p = batch_parser()
    cmds = p.feed('drag 1 1 2 2\ndrag 2 2 3 3\ndrag 50 50 70 70\n') + p.flush()
    assert len(cmds) == 2 and len(cmds[0].pen_path) == 3 and not cmds[1].pen_path
    for bad in ["drag 2 2 900 100", "penbezier 1 2 3 4", "penbezier 1 2 800 20 20 10 30 50"]:
        p = batch_parser()
        rejected, = p.feed(edges(NOSE_EDGES) + bad + '\ndone "wrong"\n') + p.flush()
        assert isinstance(rejected, Rejected)


def test_bezier_uses_both_handles_and_stays_within_control_box():
    p = batch_parser()
    c, = p.feed("penbezier 10 100 10 20 110 20 110 100\n") + p.flush()
    assert c.pen_path[0] == (10, 100) and c.pen_path[-1] == (110, 100)
    assert 20 <= len(c.pen_path) <= MAX_DRAG_POINTS
    assert (60, 40) in c.pen_path
    assert all(10 <= x <= 110 and 40 <= y <= 100 for x, y in c.pen_path)


def test_mac_planner_joins_edges_without_rounding_a_requested_octagon(monkeypatch):
    outline = tuple((x - 535, y - 290) for x, y in NOSE_EDGES)
    for task, rounded in [("在无边记画一只小猪", True), ("画一个八边形", False)]:
        model, lines, asked, state, failures = asyncio.run(_draw(
            monkeypatch, [edges(outline), 'done "画好了"'], swift=True, request=task))
        assert state == "done" and not failures and len(asked) == 1
        line, = lines
        if rounded:
            assert len(line.split()) > 80
        else:
            assert line == drag_line(outline)
        prompt = model.calls[0]["messages"][0].content
        assert "penbezier" in prompt and "\ndrag X1 Y1 X2 Y2\n" not in prompt
