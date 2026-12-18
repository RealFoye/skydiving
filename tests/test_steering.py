"""Synthetic pre-dispatch interruption, correction, and Windows Guide."""
import asyncio
import json
from dataclasses import replace

import pytest

from brain_host import as_brain_host
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server.session import HEADER, Session
from freefall.server.window_session import WindowSession, guide_shape
from test_protocol_spec import jpeg
from test_window_session import CREATE, TABLE, Pipe

ID = "7fa82ae7-5380-49b9-a29a-3626dd72576c"
STEER = {**CREATE, "capabilities": ["ax.elements", "task.steer"]}
GUIDE = {**CREATE, "mode": "guide", "modes": ["guide"], "capabilities": ["ax.elements", "draw"]}
NACK = dict(scope="escape", cmd_ids=[], released=[], revision_task="1", revision_id=ID)
CHANGE = dict(revision_id=ID, text="改成蓝色")
NEW = dict(TABLE, frame_seq=2, table="v2")


class Fixture:
    def __init__(self, guide=False):
        self.pipe = Pipe()
        self.model = FakeProvider(script=['type #1 "orange"\n'], first_token_s=15)
        self.session = WindowSession(Config(provider="window-session", decider="local", data_dir="", app_notes=False),
                                     self.pipe, factory=lambda: self.model, pictures=False)
        self.guide = guide

    async def send(self, kind, data):
        await self.session.receive(json.dumps(dict(type=kind, session=self.session.id, data=data)))

    async def start(self, original="输入橙色", *, create=None):
        await self.session.create(create or (GUIDE if self.guide else STEER))
        created = await self.pipe.next("session.created")
        assert bool(created.get("task_steering")) == (not self.guide and create is None)
        await self.send("ax.elements", TABLE)
        await self.send("input.text.append", dict(text=original))
        event = await self.pipe.next("task.updated")
        assert event["origin"] == "user" and str(event["task_id"]) == "1" and event["state"] == "active"
        if "然后" in original or "发送消息" in original:
            assert event["task_steering"] is False
        else:
            assert "task_steering" not in event

    async def stop(self, nack=NACK):
        await self.send("computer.input.nack", nack)
        event = await self.pipe.next("task.updated")
        assert str(event["task_id"]) == "1" and event["state"] == "stopped"
        assert not self.session.current and self.session.job.done()
        return event.get("revision_id")

    async def command(self, expected):
        command, = (await self.pipe.next("computer.commands"))["cmds"]
        assert command["line"] == expected
        await self.send("computer.command.results", dict(results=[dict(cmd_id=command["cmd_id"], ok=True, at=0.5)]))
        return command

    async def end(self):
        await self.session.close()


def test_revision_requires_fresh_view_single_review_and_single_new_id(monkeypatch):
    as_brain_host(monkeypatch, "windows")

    async def run():
        f = Fixture()
        try:
            await f.start()
            assert await f.stop() == ID
            await f.send("ax.elements", NEW)
            f.model = FakeProvider(script=['type #1 "蓝色"\ndone "填好了"\n'])
            await f.send("input.text.append", CHANGE)
            new = await f.pipe.next("task.updated")
            assert new["revision_id"] == ID and new["task_id"] == "2" and new["origin"] == "user"
            assert new["state"] == "active"
            confirm = await f.pipe.next("confirm.request")
            assert confirm["element_table"] == "v2" and confirm["operation"] == 'type #1 "蓝色"'
            await f.send("confirm.reply", dict(confirm_id=confirm["confirm_id"], approved=True))
            command = await f.command(confirm["operation"])
            assert command["frame_seq"] == 2 and command["cmd_id"] == confirm["cmd_id"]
            assert command["ax_only"] and "target" not in command and command["element"] == {"n": 1, "table": "v2"}
            await f.command('done "填好了"')
            done = await f.pipe.next("task.updated")
            assert done["state"] == "done" and "revision_id" not in done
            prompt = str(f.model.calls[0]["messages"])
            assert "输入橙色" in prompt and "改成蓝色" in prompt and ID not in prompt
            with pytest.raises(ValueError):
                await f.send("input.text.append", CHANGE)
        finally:
            await f.end()
    asyncio.run(run())


@pytest.mark.parametrize("change", [
    {"scope": "permission"}, {"revision_id": ID.upper()}, {"revision_id": 1}, {"revision_id": "bad"},
    {"revision_task": 1}, {"revision_task": "2"}, {"cmd_ids": ["pending"]}, {"released": ["cmd"]},
    {"extra": "ignored"}, {"revision_id": None},
])
def test_invalid_offer_always_stops_without_a_token(monkeypatch, change):
    as_brain_host(monkeypatch, "windows")

    async def run():
        f = Fixture()
        try:
            await f.start()
            assert not await f.stop(NACK | change)
            with pytest.raises(ValueError):
                await f.send("input.text.append", CHANGE)
        finally:
            await f.end()
    asyncio.run(run())


@pytest.mark.parametrize("reason", ["no_feature", "unsafe", "in_flight", "held", "first_command", "reused", "compound", "assessment"])
def test_unavailable_or_uncertain_action_cannot_be_resumed(monkeypatch, reason):
    as_brain_host(monkeypatch, "windows")

    async def run():
        f = Fixture()
        try:
            if reason == "first_command":
                f.model.first_token_s = 0
            original = {"unsafe": "发送消息给团队", "compound": "先看当前页面，然后输入橙色"}.get(reason, "输入橙色")
            await f.start(original, create=CREATE if reason == "no_feature" else None)
            if reason == "assessment":
                from freefall.commands import parse_line
                brain = f.session.brain(planning=True)
                brain._plan(parse_line("press return"))
                assert not f.session.pending and f.session.steerable is None
            if reason == "in_flight":
                f.session.pending["a"] = asyncio.get_running_loop().create_future()
            if reason == "held":
                f.session.held.add("cmd")
            if reason == "reused":
                f.session.used_revisions.add(ID)
            if reason == "first_command":
                await f.pipe.next("computer.commands")
            assert not await f.stop()
        finally:
            await f.end()
    asyncio.run(run())


@pytest.mark.parametrize("reason", ["expired", "stale", "different", "lost", "stopped", "scope", "external", "replay", "oversized"])
def test_offer_requires_same_session_target_and_new_frame(monkeypatch, reason):
    as_brain_host(monkeypatch, "windows")

    async def run():
        f = Fixture()
        try:
            await f.start()
            assert await f.stop() == ID
            if reason != "stale":
                await f.send("ax.elements", NEW)
            change = CHANGE.copy()
            if reason == "expired":
                f.session.revision = replace(f.session.revision, expires=0)
            if reason == "different":
                change["revision_id"] = "1" + ID[1:]
            if reason == "lost":
                f.session.target_app = "Different"
            if reason == "stopped":
                await f.session.stop()
            if reason == "scope":
                f.session.capture_mode = "screen"
            if reason == "external":
                change["text"] = "发送给其他人"
            if reason == "replay":
                change["replay"] = True
            if reason == "oversized":
                change["text"] = "a" * 1801
            with pytest.raises(ValueError):
                await f.send("input.text.append", change)
            assert not f.session.current and len(f.session.tasks.list()) == 1
        finally:
            await f.end()
    asyncio.run(run())


@pytest.mark.parametrize("line", ["box #1", "highlight #1", "circle #1", "arrow #1", "step 2 #1",
                                  'card #1 "搜索"', 'answer #1 "Search here"', "clear"])
def test_guide_shape_wire(monkeypatch, line):
    as_brain_host(monkeypatch, "windows")

    async def run():
        f = Fixture(guide=True)
        try:
            f.model = FakeProvider(script=[line + '\ndone "shown"\n'])
            await f.start("显示搜索框")
            command = await f.command(line)
            if line != "clear":
                assert command["target"] == {"x": 35, "y": 20, "display": 0}
                assert command["element"] == {"table": "v1", "n": 1}
            await f.command('done "shown"')
        finally:
            await f.end()
    asyncio.run(run())


@pytest.mark.parametrize("line", ["step 0 #1", "step 100 #1", "arrow 0 0 10 10", "box #1 red",
                                  'card #1 "https://evil.org"', 'answer #1 "输入你的密码"', 'card #1 "<label>"',
                                  'card #1 "' + "a" * 81 + '"', "erase @a", "clear now", "circle #3\npress #1"])
def test_guide_rejects_unanchored_or_untrusted_shapes(line):
    assert not guide_shape(dict(line=line, element={"table": "v1", "n": 1}, target={"x": 2, "y": 8}))


@pytest.mark.parametrize("case", ["fresh", "refused", "stale_table", "screen", "unknown_session"])
def test_mac_session_with_synthetic_frame_and_ax_table(monkeypatch, case):
    """Use the regular websocket session, numeric task ids and real JPEG parser."""
    as_brain_host(monkeypatch, "macos")

    async def run():
        pipe = Pipe()
        s = Session(Config(provider="fixture", decider="local", app_notes=False, data_dir="", pointer=""), pipe)
        model = FakeProvider(script=['type #1 "orange"\n'], first_token_s=15)
        monkeypatch.setattr(s, "provider_for", lambda *args: model)

        async def send(kind, data, session=None):
            await s.receive(json.dumps(dict(type=kind, session=session or s.id, data=data)))

        try:
            await s.create(dict(STEER, platform="macos", input_backend="ax",
                                capture="screen" if case == "screen" else "app"))
            created = await pipe.next("session.created")
            if case == "screen":
                assert "task_steering" not in created
                return
            assert created["task_steering"] is True
            s.media(HEADER.pack(1, 0.1, 1) + jpeg())
            await send("ax.elements", TABLE)
            await send("input.text.append", {"text": "输入橙色"})
            assert (await pipe.next("task.updated"))["task_id"] == 1
            await send("computer.input.nack", NACK)
            assert (await pipe.next("task.updated"))["revision_id"] == ID
            s.media(HEADER.pack(1, 0.2, 2) + jpeg(color="blue"))
            if case != "stale_table":
                await send("ax.elements", NEW)
            if case in ("unknown_session", "stale_table"):
                with pytest.raises(ValueError):
                    await send("input.text.append", CHANGE, "foreign" if case == "unknown_session" else None)
                assert s.current is None and s.revision is None
                return
            model = FakeProvider(script=['type #1 "蓝色"\ndone "filled"\n'])
            await send("input.text.append", CHANGE)
            old = await pipe.next("task.updated")
            assert old["state"] == "stopped" and "revision_id" not in old
            new = await pipe.next("task.updated")
            assert new["revision_id"] == ID and new["task_id"] == 2 and new["origin"] == "user"
            review = await pipe.next("confirm.request")
            assert review["operation"] == 'type #1 "蓝色"' and review["element_table"] == "v2"
            await send("confirm.reply", dict(confirm_id=review["confirm_id"], approved=case == "fresh"))
            if case == "refused":
                await asyncio.wait_for(s.job, 3)
                while not pipe.outbox.empty():
                    event = pipe.outbox.get_nowait()
                    assert event["type"] not in ("computer.commands", "confirm.request")
                return
            for expected in (review["operation"], 'done "filled"'):
                command, = (await pipe.next("computer.commands"))["cmds"]
                assert command["line"] == expected and command["frame_seq"] == 2
                if expected.startswith("type"):
                    assert command["ax_only"] and "target" not in command and command["element"]["table"] == "v2"
                await send("computer.command.results", dict(results=[dict(cmd_id=command["cmd_id"], ok=True, at=0.5)]))
            await asyncio.wait_for(s.job, 3)
            assert s.tasks.get(2).status == "done" and 2 not in s.stopped
            with pytest.raises(ValueError):
                await send("task.activate", {"task_id": 2})
        finally:
            await s.close()
    asyncio.run(run())
