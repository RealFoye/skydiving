"""Exercise parallel tasks without opening an application or a socket."""
import asyncio
import json
from contextlib import asynccontextmanager
from dataclasses import replace

import pytest

from brain_host import as_brain_host
from freefall.brain.lanes import COLORS, TAGGED, Lane
from freefall.brain.loop import RunResult
from freefall.brain.workflow import Step, parse_steps, schedule
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server import Hub, Session
from freefall.server.window_session import WindowSession
from test_protocol_spec import envelope, errors
from test_window_session import CREATE, FIELD, TABLE, Pipe

GROUP = "33333333-1111-4222-8888-100000000001"
PAUSE = dict(held=[], pointer=dict(x=0, y=0), lane_paused=True)
RESUME = dict(PAUSE, lane_paused=False)


def create(slot="1", platform="windows", **changes):
    app = "Fixture " + slot
    return {**CREATE, "target_app": app, "platform": platform, "app_notes": False,
            "input_backend": "ax" if platform == "macos" else "uia",
            "lane_id": slot, "lane_group": GROUP, "lane_window": f"{slot}-20-987",
            "lane_color": COLORS[slot], "lane_label": app, **changes}


class LanePipe(Pipe):
    def __init__(self, metadata, model=None):
        super().__init__()
        self.lane = Lane.parse(metadata)
        self.model = model
        self.events = []
        self.put("session.create", metadata)

    async def send(self, text):
        ev = json.loads(text)
        if ev["type"] in TAGGED:
            actual = {k: v for k, v in ev["data"].items() if k.startswith("lane_")}
            assert actual == self.lane.tags
        if self.sid:
            assert self.sid == ev["session"]
        self.events.append(ev["type"])
        await super().send(text)

    def observe(self, seq=1, title=None):
        field = dict(FIELD, title=title, role="AXButton") if title else FIELD
        self.put("ax.elements", dict(TABLE, table=f"l{self.lane.id}e{seq}", frame_seq=seq, elements=[field]))

    def result(self, command):
        self.put("computer.command.results", {"results": [{"cmd_id": command["cmd_id"], "ok": True, "at": 0.1}]})


@asynccontextmanager
async def connected(hub, metadata, model=None):
    pipe = LanePipe(metadata, model)
    job = asyncio.create_task(hub.websocket(pipe))
    try:
        pipe.sid = (await pipe.next("session.created"))["session"]
        yield pipe
    finally:
        pipe.inbox.put_nowait(None)
        await asyncio.wait_for(job, 3)


def test_validation_of_all_optional_fields_and_defaults():
    assert Lane.parse(CREATE) is None
    assert not errors(envelope("session.create", create()))
    assert not errors(envelope("client.state", PAUSE))
    for key in ("lane_group", "lane_id", "lane_color", "lane_label", "lane_window"):
        d = create()
        del d[key]
        with pytest.raises(ValueError):
            Lane.parse(d)
    for spec in (dict(lane_id="0"), dict(lane_color="#047568"), dict(lane_group=GROUP.upper().replace("4", "5")),
                 dict(lane_label="not the app"), dict(lane_label="A\nB", target_app="A\nB"),
                 dict(lane_group="a" * 36), dict(lane_window="path\\x"), dict(lane_window="../a"),
                 dict(lane_paused=True), dict(lane_color=None), dict(lane_window=[]), dict(app_notes=True),
                 dict(confirmations=0), dict(full_authority=True), dict(input_backend="hid"), dict(drive_consent=True), dict(mode="drive"),
                 dict(capture="screen"), dict(capabilities=["ax.elements", "live"]), dict(displays=[{"id": 3}])):
        with pytest.raises(ValueError):
            Lane.parse(create(**spec))
    assert not parse_steps("甲，同时乙", [{"text": "甲，", "kind": "act", "needs": [], "lane_id": "2"},
                                    {"text": "同时乙", "kind": "act", "needs": []}])


def test_hub_exclusive_input_and_disconnect_release(monkeypatch):
    as_brain_host(monkeypatch, "macos")

    async def run():
        hub = Hub(Config(log_sessions=True, pointer="dexter", data_dir="unused"))
        other = Session(Config(data_dir=""), Pipe())
        other.coordinator = hub.lanes
        other.mode = "drive"

        async def refuse(data):
            pipe = Pipe()
            pipe.put("session.create", data)
            await asyncio.wait_for(hub.websocket(pipe), 2)
            assert pipe.closed and pipe.outbox.empty()

        try:
            other.acting = True
            assert hub.lanes.claim(other)
            await refuse(create(platform="macos"))
            other.acting = False
            other.held.add("shift")
            await refuse(create(platform="macos"))
            other.held.clear()
            async with connected(hub, create(platform="macos")):
                session, = hub.sessions
                assert session.cfg.data_dir == "" and session.telemetry is None and session.pointer() is None
                assert session.cfg is not hub.cfg and hub.cfg.data_dir == "unused" and not session.app_notes
                assert await other.request("key", "computer.commands", 1, cmds=[]) == {
                    "ok": False, "error": "desktop_busy"}
                assert other.ws.outbox.empty()
                await refuse(create(platform="macos"))
                await refuse(create("2", "macos", lane_window="1-20-987"))
                await refuse(create("2", "macos", lane_group=GROUP[:-1] + "0"))
                await refuse(create("2"))
                async with connected(hub, create("2", "macos")), connected(hub, create("3", "macos")):
                    assert len(hub.sessions) == 3
                    await refuse(create("2", "macos", lane_window="other"))
            assert not hub.sessions and hub.lanes.claim(other)
            async with connected(hub, create(platform="macos")):
                assert len(hub.sessions) == 1
        finally:
            await other.close()
    asyncio.run(run())


def test_scheduler_disjoint_windows_overlap_same_window_and_foreground_are_serial():
    async def run():
        first, second = Lane.parse(create()), Lane.parse(create("2"))
        entered = set()
        done = set()
        event = asyncio.Event()

        async def perform(i, step, inputs):
            entered.add(i)
            if i in (1, 2):
                if {1, 2} <= entered:
                    event.set()
                await event.wait()
                assert 3 not in entered or 1 in done
            if i == 3:
                assert 1 in done
            if i == 4:
                assert {1, 2, 3} <= done
            if i == 5:
                assert 4 in done and inputs == {1: "1"}
            done.add(i)
            return RunResult("done", str(i))

        steps = [Step("A", "act", (), first), Step("B", "act", (), second),
                 Step("A2", "act", (), replace(first, id="3")), Step("drive", "act", ()),
                 Step("B2", "read", (1,), second)]
        result = await asyncio.wait_for(schedule(steps, perform), 1)
        assert result.summary == "2\n3\n4\n5"
    asyncio.run(run())


def fixture_hub():
    return Hub(Config(provider="window-session", decider="local", data_dir="", max_turns=2),
               session_factory=lambda cfg, ws: WindowSession(cfg, ws, factory=lambda: ws.model, pictures=False))


def test_three_sessions_pause_review_and_stop_are_independent(monkeypatch):
    as_brain_host(monkeypatch, "windows")

    async def run():
        hub = fixture_hub()
        models = [FakeProvider(script=[line + "\n"]) for line in
                  ('press #1', 'type #1 "乙"', 'type #1 "丙"\ndone "丙完成"')]
        async with (connected(hub, create(), models[0]) as one,
                    connected(hub, create("2"), models[1]) as two,
                    connected(hub, create("3"), models[2]) as three):
            one.observe(title="Delete document")
            one.put("input.text.append", {"text": "检查删除操作"})
            review = await one.next("confirm.request")
            assert review["element_table"] == "l1e1" and review["operation"] == "press #1"
            two.observe()
            two.put("client.state", PAUSE)
            two.put("input.text.append", {"text": "填写乙"})
            three.observe()
            three.put("input.text.append", {"text": "填写丙"})
            for line in ('type #1 "丙"', 'done "丙完成"'):
                cmd, = (await three.next("computer.commands"))["cmds"]
                assert cmd["line"] == line and "target" not in cmd and "image" not in cmd
                assert cmd["mode"] == "background" and cmd["seq"] == cmd["frame_seq"] == 1
                if line.startswith("type"):
                    assert cmd["ax_only"] and cmd["element"] == {"table": "l3e1", "n": 1}
                three.result(cmd)
            while (await three.next("task.updated"))["state"] == "active":
                pass
            assert "computer.commands" not in one.events + two.events
            two.put("ax.elements", dict(table="l2e1", frame_seq=2, frame=TABLE["frame"], unchanged=True))
            two.put("client.state", RESUME)
            cmd, = (await two.next("computer.commands"))["cmds"]
            assert cmd["element"]["table"] == "l2e1"
            two.put("computer.input.nack", dict(scope="escape", cmd_ids=[cmd["cmd_id"]], released=[]))
            one.put("confirm.reply", dict(confirm_id=review["confirm_id"], approved=False))
            one.put("computer.input.nack", dict(scope="escape", cmd_ids=[], released=[]))
            for model in models:
                assert model.calls and not model.calls[0]["images"]
                assert GROUP not in repr(model.calls) and "-20-987" not in repr(model.calls)
        assert "computer.commands" not in one.events and two.events.count("computer.commands") == 1
        assert not hub.sessions
    asyncio.run(run())


@pytest.mark.parametrize("invalid", ["unknown_session", "resume_stale", "clipboard", "media", "drive", "held"])
def test_lane_protocol_violation_closes_only_offending_connection(monkeypatch, invalid):
    as_brain_host(monkeypatch, "windows")

    async def run():
        hub = fixture_hub()
        async with connected(hub, create()) as pipe, connected(hub, create("2")) as other:
            pipe.observe()
            if invalid == "unknown_session":
                pipe.inbox.put_nowait(json.dumps(dict(type="client.state", session=other.sid, data=PAUSE)))
            elif invalid == "resume_stale":
                pipe.put("client.state", PAUSE)
                pipe.put("client.state", RESUME)
            elif invalid == "media":
                pipe.inbox.put_nowait(b"\x01private")
            elif invalid == "clipboard":
                pipe.put("answer.insert", {"text": "clipboard"})
            else:
                pipe.put("client.state", dict(PAUSE, **{"drive_consent": True} if invalid == "drive" else {"held": ["cmd"]}))
            for _ in range(20):
                if pipe.closed:
                    break
                await asyncio.sleep(0)
            assert pipe.closed and not other.closed and "computer.commands" not in pipe.events
    asyncio.run(run())


@pytest.mark.parametrize("line", ['press ctrl+l', 'click 10 10', 'type "hello"', 'copy 1 1 2 2', 'scroll 0 1'])
def test_no_fallback_to_physical_input_or_pixels(monkeypatch, line):
    as_brain_host(monkeypatch, "windows")

    async def run():
        model = FakeProvider(script=[line + "\n"])
        hub = fixture_hub()
        async with connected(hub, create(), model) as pipe:
            session, = hub.sessions
            pipe.observe()
            pipe.put("input.text.append", {"text": "点击"})
            for _ in range(100):
                if session.job:
                    break
                await asyncio.sleep(0)
            await asyncio.wait_for(session.job, 4)
            assert not {"confirm.request", "computer.commands"} & set(pipe.events)
    asyncio.run(run())
