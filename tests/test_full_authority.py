"""Full authority: the user's explicit opt-in to never be asked.

Every action the gate would ask about runs at once. Every denial still
denies: protected inputs, dangerous shell text and the kill switch are not
prompts, so full authority does not reach them.
"""
import asyncio

import pytest

from freefall.commands import Command, parse_line
from freefall.decide.fake import FakeDecider
from freefall.safety.gate import SafetyGate

from test_server import DELETE, ack, as_brain_host, client, send, until


def never_asked():
    async def confirm(cmd, verdict):
        raise AssertionError(f"asked about {cmd.raw}: {verdict.reason}")
    return confirm


def gate(**kw):
    return SafetyGate(FakeDecider({"risk": 4}), live=True, fast_path=False, confirm=never_asked(), **kw)


ASKS = [
    Command("el_press", {"element": {"role": "AXButton", "id": "btnSendMessage"}}, "press #3"),
    Command("el_press", {"element": {"role": "AXButton", "title": "立即付款"}}, "press #4"),
    Command("el_press", {"element": {"role": "AXButton", "title": "删除草稿"}}, "press #5"),
    parse_line("click 120 80"), parse_line("drag 1 2 30 40"), parse_line("press cmd+delete"),
    parse_line("press return"), parse_line(r'type "第一行\n第二行"'), parse_line('type "成都信息工程大学"'),
]


@pytest.mark.parametrize("command", ASKS, ids=lambda c: c.raw)
def test_full_authority_runs_what_would_ask(command):
    assert asyncio.run(gate(confirmations=False).check(command)).action != "allow"
    verdict = asyncio.run(gate(full_authority=True).check(command))
    assert verdict.action == "allow" and "full authority" in verdict.reason


@pytest.mark.parametrize("command", [
    Command("el_type", {"element": {"role": "AXSecureTextField", "title": "密码"}, "text": "x"}, "type #2"),
    parse_line('type "rm -rf ~"'),
], ids=lambda c: c.raw)
def test_full_authority_never_lifts_a_denial(command):
    assert asyncio.run(gate(full_authority=True).check(command)).action == "deny"


def test_full_authority_changes_nothing_in_dry_run():
    verdict = asyncio.run(SafetyGate(FakeDecider({"risk": 4}), live=False, fast_path=False,
                                     full_authority=True).check(ASKS[0]))
    assert verdict.action == "confirm"


def test_session_runs_a_deletion_without_a_prompt(monkeypatch):
    as_brain_host(monkeypatch, "macos")

    async def run():
        async with client("background", full_authority=True) as (ws, s):
            assert s.full_authority and s.confirmations is False
            work = asyncio.create_task(s.call("act", lines=[DELETE]))
            # until() fails on a confirm.request only by timing out; the
            # command must arrive first.
            command = (await until(ws, "computer.commands"))["cmds"][0]
            assert command["line"] == DELETE
            await ack(ws, command)
            assert (await work) == [f"{DELETE} (ok)"]

    asyncio.run(run())


def test_session_without_the_opt_in_still_asks(monkeypatch):
    as_brain_host(monkeypatch, "macos")

    async def run():
        async with client("background", full_authority=False) as (ws, s):
            assert not s.full_authority
            work = asyncio.create_task(s.call("act", lines=[DELETE]))
            request = await until(ws, "confirm.request")
            await send(ws, "confirm.reply", confirm_id=request["confirm_id"], approved=False)
            assert "denied" in (await work)[-1]

    asyncio.run(run())


@pytest.mark.parametrize("value", ["yes", 1, None])
def test_full_authority_must_be_a_boolean(monkeypatch, value):
    as_brain_host(monkeypatch, "macos")

    async def run():
        with pytest.raises(Exception):
            async with client("background", full_authority=value):
                pass

    asyncio.run(run())
