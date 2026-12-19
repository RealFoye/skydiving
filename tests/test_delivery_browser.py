"""What counts as sending a message (decided with the author on 2026-12-19).

- Words that only qualify a send ("如果", "等我", "先写", "预览", "定时") still
  hold back a send the request asks for, but no longer make a request about
  writing a message on their own.
- Return in the browser's address bar or on a search engine's page opens a
  page or runs a search. It is never a send, so it never asks for a delivery
  review and never ends the task as a send that was not asked for.
- Chat apps, web pages that are not a search engine and Send buttons keep
  the delivery rules unchanged.
"""
import asyncio
from unittest.mock import AsyncMock

import pytest

from brain_host import as_brain_host
from freefall.commands import Command, parse_line
from freefall.config import Config
from freefall.safety.delivery import Delivery
from freefall.safety.gate import Verdict
from freefall.server.dispatch import WireGate
from freefall.server.session import Session
from test_protocol_spec import FakeWS


@pytest.mark.parametrize("text", [
    "用浏览器的百度 ，然后搜索成都信息工程大学 ，然后点到成都信息工程大学的官网里面。告诉我我如果要找教务处应该点哪里",
    "打开浏览器 ，然后用百度搜索一下成都信息工程大学官网 ，然后看一下那个页面。中 ，如果我要去教务处应该点哪里。",
    "等我看完再说，先打开计算器", "先写成都信息工程大学到 Word 里", "定时提醒的设置在哪里", "预览一下这张图片",
    "如果不发生错误就继续往下做",
])
def test_conditional_words_alone_are_not_message_writing(text):
    delivery = Delivery.for_request(text)
    assert not delivery.requested and not delivery.composing


@pytest.mark.parametrize("text", [
    "在微信里跟余潇说一声晚上一起吃饭", "回复他好的，明天见", "告诉张三明天上午开会", "对他说谢谢",
    "通知大家下午三点开会", "在群里给小林留言说文件放好了", "Tell Bob the build is green", "reply to Anna: ok",
])
def test_everyday_ways_to_ask_for_a_message_are_sends(text):
    # These used to pass as no send at all, so the planner was refused at
    # the Send button and the task ended.
    assert Delivery.for_request(text).requested


@pytest.mark.parametrize("text", [
    "告诉我教务处在哪", "告诉一下我结果", "和我说说这个网页讲了什么", "给我讲讲这张图", "然后告诉。我教务处应该点哪里。",
    "跟自己说一声加油",
])
def test_asking_the_agent_to_tell_me_is_not_a_send(text):
    assert not Delivery.for_request(text).requested


@pytest.mark.parametrize("text", [
    "如果他回复了就发消息给他", "等我确认后再发送给小林", "先写一封邮件，预览后再发", "定时发送一条消息给研发群",
])
def test_conditional_words_still_hold_back_a_send(text):
    delivery = Delivery.for_request(text)
    assert delivery.composing and not delivery.requested


@pytest.mark.parametrize("text", ["只写草稿", "帮我起草一段话", "写好了别发", "Draft a reply, do not send"])
def test_explicit_drafts_still_count_as_message_writing(text):
    delivery = Delivery.for_request(text)
    assert delivery.composing and not delivery.requested


def line(text):
    return parse_line(text)


def reviews(gate):
    """Delivery reviews asked, not the other prompts (a coordinate click
    asks on its own)."""
    return sum(call.args[1].reason == "delivery review" for call in gate.confirm.await_args_list)


async def gate_for(request, front=None, platform="macos"):
    s = Session(Config(provider="fake", decider="fake"), FakeWS())
    await s.create(dict(mode="background", modes=["background"], platform=platform, confirmations=True))
    s.cmd_id = "c_1"
    if front:
        s.state["frontmost_app"] = front
    gate = WireGate(s, None)
    gate.confirm = AsyncMock(return_value=True)
    gate.delivery = Delivery.for_request(request)
    return s, gate


async def run_lines(gate, lines, targets=None):
    """Each line through the ordered gate as an allowed assessment would
    reach it. Returns the final actions."""
    out = []
    for text in lines:
        cmd = line(text)
        verdict = Verdict("allow")
        if targets and text in targets:
            verdict = await gate.assess(cmd, targets=targets[text])
        out.append((await gate.finalize(cmd, verdict)).action)
    return out


SEARCHES = {
    "home page": ['open "Safari"', "press cmd+l", 'type "baidu.com"', "press return", "wait 1500",
                  'type "怎么给老师发邮件"', "press return", "click 20 20"],
    "terms in the address bar": ['open "Google Chrome"', "press cmd+t", 'type "怎么给老师发邮件"', "press return",
                                 "click 20 20"],
    "typed line break": ['open "Safari"', "press cmd+l", 'type "https://www.baidu.com/s?wd=发邮件\\n"', "wait 2000",
                         "click 20 20"],
    "browser already in front": ["press cmd+l", 'type "bing.com"', "press return", 'type "群发消息"',
                                 "press return", "click 20 20"],
}


@pytest.mark.parametrize("case", sorted(SEARCHES))
def test_return_in_the_address_bar_or_a_search_engine_is_not_a_send(monkeypatch, case):
    as_brain_host(monkeypatch, "macos")

    async def run():
        # The request asks to send, so any Return after typing would count.
        s, gate = await gate_for("用百度搜一下怎么给老师发邮件，然后发消息告诉小林",
                                 front="Safari" if case == "browser already in front" else "Finder")
        assert gate.delivery.requested
        actions = await run_lines(gate, SEARCHES[case])
        assert set(actions) == {"allow"}, actions
        assert reviews(gate) == 0
        assert not gate.delivery.submitted and not gate.delivery.typed
        await s.close()
    asyncio.run(run())


def test_return_in_a_named_address_bar_is_not_a_send(monkeypatch):
    as_brain_host(monkeypatch, "windows")

    async def run():
        s, gate = await gate_for("在聊天应用给研发群发消息说“周五见”", platform="windows")
        bar = {"role": "Edit", "title": "Address and search bar"}
        typed = Command("el_type", {"element": bar, "text": "baidu.com"}, 'type #1 "baidu.com"')
        assert (await gate.finalize(typed, Verdict("allow"))).action == "allow"
        enter = line("press return")
        assert (await gate.finalize(enter, await gate.assess(enter, targets=[bar]))).action == "allow"
        assert reviews(gate) == 0 and not gate.delivery.submitted
        await s.close()
        # Text typed with no named target; only the focus report at Return
        # names the address bar.
        s, gate = await gate_for("在聊天应用给研发群发消息说“周五见”", platform="windows")
        plain = line('type "bing.com"')
        assert (await gate.finalize(plain, Verdict("allow"))).action == "allow"
        assert gate.delivery.typed == "bing.com"
        assert (await gate.finalize(enter, await gate.assess(enter, targets=[bar]))).action == "allow"
        assert reviews(gate) == 0 and not gate.delivery.submitted
        await s.close()
    asyncio.run(run())


def test_the_same_keys_in_a_chat_app_are_still_a_send(monkeypatch):
    as_brain_host(monkeypatch, "macos")

    async def run():
        s, gate = await gate_for("给研发群发消息说“周五见”")
        actions = await run_lines(gate, ['open "WeChat"', "press cmd+l", 'type "周五见"', "press return"])
        assert actions == ["allow", "allow", "allow", "allow"]
        assert reviews(gate) == 1 and gate.delivery.submitted
        # After a send other work goes on. Only the same message again is refused.
        assert (await gate.finalize(line("click 20 20"), Verdict("allow"))).action == "allow"
        assert await run_lines(gate, ['type "周五见"', "press return"]) == ["allow", "deny"]
        await s.close()
    asyncio.run(run())


def test_a_web_chat_reached_by_address_still_sends_with_review(monkeypatch):
    as_brain_host(monkeypatch, "macos")

    async def run():
        s, gate = await gate_for("在网页版微信给研发群发消息说“周五见”")
        actions = await run_lines(gate, ['open "Safari"', "press cmd+l", 'type "wx.qq.com"', "press return",
                                         "wait 3000", 'type "周五见"', "press return"])
        assert set(actions) == {"allow"}
        assert reviews(gate) == 1 and gate.delivery.submitted
        await s.close()
    asyncio.run(run())


def test_leaving_the_search_engine_page_ends_the_exemption(monkeypatch):
    as_brain_host(monkeypatch, "macos")

    async def run():
        s, gate = await gate_for("给研发群发消息说“周五见”")
        # A result opens another site: typing there is a message again.
        actions = await run_lines(gate, ['open "Safari"', "press cmd+l", 'type "baidu.com"', "press return",
                                         "click 20 20", 'type "周五见"', "press return"])
        assert set(actions) == {"allow"}
        assert reviews(gate) == 1 and gate.delivery.submitted
        await s.close()
    asyncio.run(run())


def test_a_message_not_asked_to_be_sent_is_still_refused_in_a_chat_app(monkeypatch):
    as_brain_host(monkeypatch, "macos")

    async def run():
        s, gate = await gate_for("看看微信里张三的消息，先写个草稿")
        actions = await run_lines(gate, ['open "WeChat"', 'type "好的"', "press return"])
        assert actions == ["allow", "allow", "deny"]
        await s.close()
    asyncio.run(run())
