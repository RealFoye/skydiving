"""Real private-window routing and generated pixels, never OS input."""
import asyncio

import pytest

from brain_host import as_brain_host
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server.pen import stroke_only_change
from freefall.server.session import HEADER
from freefall.server.window_session import WindowSession, run_session
from freefall.types import Frame
from test_pen_strokes import NOSE_EDGES, PIG, PIG_PATHS, RAW_PIG, batch_parser, edges, picture
from test_window_session import CREATE, Pipe


PAINT = dict(CREATE, target_app="mspaint.exe", client="freefall-windows/gui",
             capabilities=["ax.elements", "drag.path", "task.questions"])


def test_continuation_needs_only_the_expected_ink():
    def frame(paths, seq):
        return Frame(picture(paths), 240, 170, 1.0, seq=seq)
    before = frame([], 1)
    path = ((50, 60), (75, 40), (100, 60))
    assert stroke_only_change(before, frame([path], 2), path)
    assert not stroke_only_change(before, frame([], 2), path)
    assert not stroke_only_change(before, frame([path], 1), path)
    assert not stroke_only_change(before, frame([path, ((8, 120), (228, 160))], 2), path)


@pytest.mark.parametrize("pictures,override", [
    (False, {}), (True, {"target_app": "other.exe"}), (True, {"client": "other"}),
    (True, {"mode": "guide", "modes": ["guide"]}), (True, {"drive_consent": True}),
    (True, {"confirmations": False}), (True, {"capture": "screen"}),
])
def test_no_capture_takeover_or_authority_expansion(pictures, override):
    async def run():
        s = WindowSession(Config(), Pipe(), factory=lambda: None, pictures=pictures)
        try:
            with pytest.raises(ValueError):
                await s.create(dict(PAINT, **override))
            assert not s.window_strokes
        finally:
            await s.close()
    asyncio.run(run())


ROUND = (edges(tuple((x - 505, y - 285) for x, y in NOSE_EDGES))
         + "penbezier 100 128 100 150 140 150 140 128")


@pytest.mark.parametrize("drawing,changed", [(PIG, False), (RAW_PIG, False), (RAW_PIG, True),
                                             (ROUND, False), (ROUND, True)],
                         ids=["penpath", "legacy-moves", "recheck-after-unexpected-change",
                              "oval-and-bezier", "replan-oval-and-bezier"])
def test_each_stroke_binds_its_own_approval_and_fresh_window(monkeypatch, drawing, changed):
    as_brain_host(monkeypatch, "windows")
    expected = PIG_PATHS
    if drawing == ROUND:
        p = batch_parser()
        explicit = "penellipse 75 60 165 115\npenbezier 100 128 100 150 140 150 140 128"
        oval, curve = p.feed(explicit) + p.flush()
        expected = (oval.pen_path, curve.pen_path)
        assert len(expected[0]) >= 40 and len(expected[1]) >= 20

    async def run():
        pipe = Pipe()
        script = [drawing + '\ndone "pig"']
        if changed:
            # A new mark outside the first stroke invalidates the rest of the
            # queue. Even if the planner repeats its batch, keep visible ink.
            script.append(script[0])
        model = FakeProvider(script=script)
        model.supports_images = True
        job = asyncio.create_task(run_session(lambda: model, True, pipes=pipe))

        def observe(count):
            seq = count + 1
            paths = list(expected[:count])
            if count and changed:
                paths.append(((8, 156), (228, 156)))
            pipe.inbox.put_nowait(HEADER.pack(1, 0.1 * seq, seq) + picture(paths))
            pipe.put("media.frame.meta", dict(seq=seq, width=240, height=170, display=0, windows=1))
            pipe.put("ax.elements", dict(table="v1", frame_seq=seq, frame=[240, 170],
                                        **({"unchanged": True} if count else {"elements": []})))

        try:
            pipe.put("session.create", PAINT)
            pipe.sid = (await pipe.next("session.created"))["session"]
            observe(0)
            pipe.put("input.text.append", {"text": "在当前画布上画一只小猪"})
            for count, path in enumerate(expected):
                r = await pipe.next("confirm.request")
                assert len(model.calls) == (2 if changed and count else 1)
                assert "one yes" not in r["summary"]
                pipe.put("confirm.reply", dict(confirm_id=r["confirm_id"], approved=True))
                cmd, = (await pipe.next("computer.commands"))["cmds"]
                assert cmd["line"] == r["operation"] and cmd["cmd_id"] == r["cmd_id"]
                assert cmd["frame_seq"] == count + 1 and cmd["mode"] == "background"
                coords = [int(n) for n in cmd["line"].split()[1:]]
                points = tuple(zip(coords[::2], coords[1::2]))
                assert len(points) == max(len(path), 3) and (points[0], points[-1]) == (path[0], path[-1])
                if drawing == ROUND:
                    assert points == path
                pipe.put("computer.command.results", {"results": [{"cmd_id": cmd["cmd_id"], "ok": True, "at": 0.5}]})
                observe(count + 1)
            last, = (await pipe.next("computer.commands"))["cmds"]
            assert last["line"] == 'done "pig"'
            pipe.put("computer.command.results", {"results": [{"cmd_id": last["cmd_id"], "ok": True, "at": 0.5}]})
            while (update := await pipe.next("task.updated"))["state"] == "active":
                pass
            assert update["state"] == "done"
            assert len(model.calls) == (2 if changed else 1)
        finally:
            pipe.inbox.put_nowait(None)
            await job
    asyncio.run(run())
