"""The author's own spoken requests must run to the end.

On 2026-12-18 the agent searched Baidu and clicked into the university's
official site. On 2026-12-19 the same kind of request, said eight different
ways, stopped before or right after the search: a wording rule took "官网"
for where to search, or "如果" for a message to hold back, and ended the
task. Each sentence below is what the author said, word for word, and each
action script is what the real model did on one of those days.

The brain runs as in the app (drive mode, the offline local checker); a
scripted model stands in for the real one and the client is simulated in
memory, so nothing touches the real screen, keyboard or network.
"""
import asyncio
import json

import pytest

from brain_host import as_brain_host
from ws_test_server import socket_dir, ws_connection
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server import Hub
from test_server import frame, send

SAID = [
    # 2026-12-18 12:44, which worked.
    "打开浏览器 ，帮我用百度搜索成都信息工程大学并点进成都信息工程大学的关。网。",
    # 2026-12-19, which did not.
    "打开浏览器用百度搜索成都信息工程大学官网 ，然后点进成都信息工程大学官网 ，然后。在那个页面找一下 ，如果我要去教务处应该点哪里",
    "打开浏览器 ，然后用百度搜索一下成都信息工程大学官网 ，然后点进成都信息工程大学官网 ，然后看一下那个页面。中 ，如果我要去教务处应该点哪里。",
    "打开浏览器用百度搜索成都信息工程大学 ，然后搜索出来他的官网点到他的学校官网里面去 ，然后告诉。我教务处应该点哪里。",
    "打开浏览器用百度搜索成都信息工程大学 ，然后点进成都信息工程大学的官网告诉我。教务处应该点哪里。",
    "用浏览器百度 ，然后搜索成都信息工程大学的官网 ，然后点进他的官网里面 ，然后告诉我教务处应该点哪里。",
    "用浏览器打开百度搜索成都信息工程大学官网 ，然后点进他的官网里面 ，然后告诉我教务处应该点哪里。",
    "用浏览器的百度 ，然后搜索成都信息工程大学 ，然后点到成都信息工程大学的官网里面。告诉我我如果要找教务处应该点哪里",
    "用浏览器搜索成都信息工程大学官网 ，然后呢 ，点进搜索来的官网里面 ，然后后去成都信息工程大学官网那个页面告诉我教务处应该点哪里。",
]

DID = {
    # 2026-12-18: a Baidu address with the terms, then the "学校官网" result.
    "engine address": [
        'open "Safari"', "wait 1500", "press cmd+l", 'type "https://www.baidu.com/s?wd=成都信息工程大学"',
        "press return", "wait 3000", "click 60 40", "wait 3000",
    ],
    # 2026-12-19 15:15: Baidu's home page, then its search box.
    "engine home page": [
        'open "Safari"', "press cmd+l", 'type "baidu.com"', "press return", "wait 1500",
        'type "成都信息工程大学官网"', "press return", "wait 2000", "click 60 40 left", "wait 2000",
    ],
}
REPORT = 'done "教务处在官网顶部导航栏"'


async def drive(request, lines, *, full_authority):
    """Run one request to its end. The client acknowledges every command and
    approves every prompt. Returns the lines sent and the final task event."""
    planner = FakeProvider(script=["\n".join(lines + [REPORT]) + "\n"] * 6)
    hub = Hub(Config(provider="deepseek:deepseek-flash", decider="local", stt="fake:search"))
    sent, prompts = [], []
    with pytest.MonkeyPatch.context() as mp:
        mp.setattr("freefall.server.session.get_provider", lambda *_: planner)
        with socket_dir() as tmp:
            async with ws_connection(hub.websocket, tmp + "/ws") as ws:
                await send(ws, "session.create", mode="drive", modes=["dry-run", "drive"], drive_consent=True,
                           full_authority=full_authority, platform="macos")
                await ws.send(frame())
                await send(ws, "media.frame.meta", seq=17, display=7)
                await send(ws, "input.text.append", text=request)
                async with asyncio.timeout(20):
                    while True:
                        event = json.loads(await ws.recv())
                        kind, data = event["type"], event["data"]
                        if kind == "computer.commands":
                            sent += [c["line"] for c in data["cmds"]]
                            await send(ws, "computer.command.results",
                                       results=[dict(cmd_id=c["cmd_id"], at=1, ok=True) for c in data["cmds"]])
                        elif kind == "confirm.request":
                            prompts.append(data["summary"])
                            await send(ws, "confirm.reply", confirm_id=data["confirm_id"], approved=True)
                        elif kind == "error":
                            return sent, prompts, data
                        elif kind == "task.updated" and data.get("state") not in (None, "active"):
                            return sent, prompts, data


@pytest.mark.parametrize("did", sorted(DID))
@pytest.mark.parametrize("request_text", SAID)
def test_the_author_s_requests_reach_the_official_site(monkeypatch, request_text, did):
    as_brain_host(monkeypatch, "macos")
    sent, prompts, end = asyncio.run(drive(request_text, DID[did], full_authority=True))
    assert end.get("state") == "done", end
    assert sent == DID[did] + [REPORT]
    assert prompts == []  # full authority asks nothing


@pytest.mark.parametrize("request_text", [SAID[2], SAID[7], SAID[8]])
def test_without_full_authority_they_ask_and_still_finish(monkeypatch, request_text):
    as_brain_host(monkeypatch, "macos")
    lines = DID["engine home page"]
    sent, prompts, end = asyncio.run(drive(request_text, lines, full_authority=False))
    assert end.get("state") == "done", end
    assert sent == lines + [REPORT]
    assert prompts  # Return with unknown focus and the coordinate click still ask
