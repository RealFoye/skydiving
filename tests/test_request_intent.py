"""No real desktop. Verify original intent through the planner and wire gates."""
import asyncio

import pytest

from brain_host import as_brain_host
from freefall.brain.intent import RequestScope, StepIntent, plain_request
from freefall.brain.workflow import combined_read, compound, parse_steps
from freefall.commands import Command
from freefall.providers.fake import FakeProvider
from freefall.server.window_session import run_session
from test_window_session import CREATE, FIELD, TABLE, Pipe


def cmd(verb, role="field", title="Search", value="admissions", **other):
    return Command(verb, dict(element=dict(role=role, title=title, **other), text=value), "")


@pytest.mark.parametrize("request_text", [
    "在学校官网里面搜索关键词", "在这个网站查找校历", "只在官網搜尋招生", "在 example.edu.cn 上查找指南",
    "Find admissions on campus.edu", "Search within this website for dates", "在学校官网查校历",
    "先在本站检索报名表，再写入同一份文档",
    "在学校官网找一下课程安排", "帮我在这所大学的网站查一查新生报到时间", "请在这个站点查下医保报销",
])
def test_an_in_site_search_is_advice_never_a_refusal(request_text):
    # The author chose this on 2026-12-19: telling a site to search inside
    # from a site to find by wording alone kept ending tasks before the first
    # step, so where to search guides the model and blocks nothing.
    scope = RequestScope.from_text(request_text)
    assert scope.site and scope.within
    intent = StepIntent.for_step("搜索下一个", scope)
    assert intent.search and intent.constrained
    for title in ("地址栏", "输入网址", "Search or type URL", "百度搜索", "Google search", "Web search", "New tab", ""):
        assert not intent.refusal(cmd("el_type", title=title), set())
    for verb in ("open", "move", "point", "type", "click", "scroll"):
        assert not intent.refusal(cmd(verb), set())
    assert not intent.refusal(cmd("press"), {"cmd", "f"})
    assert not intent.refusal(cmd("el_type", value="https://example.edu"), set())
    assert not intent.refusal(cmd("el_type", title="站内搜索"), set())
    hint = intent.hint()
    assert "prefer that site's own search field" in hint and "finish the task" in hint
    assert "stop" not in hint.casefold() and "never" not in hint.casefold()


def press(*keys):
    return Command("press", {"keys": list(keys)}, "")


def typed(text):
    return Command("type", {"text": text}, "")


def opened(text):
    return Command("open", {"text": text}, "")


# The author's own request (2026-12-19). 官网 is what Baidu looks for, not
# where to search, so nothing locks the browser.
@pytest.mark.parametrize("request_text", [
    "打开浏览器 ，然后用百度搜索一下成都信息工程大学官网 ，然后点进成都信息工程大学官网 ，然后看一下那个页面。中 ，如果我要去教务处应该点哪里。",
    "用百度搜索成都信息工程大学官网", "帮我在必应上查一下南京邮电大学的官方网站",
    "Search Google for the official site of Chengdu University",
])
def test_a_site_being_searched_for_does_not_lock_the_request(request_text):
    scope = RequestScope.from_text(request_text)
    intent = StepIntent.for_step(request_text)
    assert not scope.site and not intent.search
    for command, keys in ((opened("Safari"), set()), (press("cmd", "l"), {"cmd", "l"}),
                          (typed("https://www.baidu.com/s?wd=成都信息工程大学官网"), set()),
                          (press("return"), {"return"}), (cmd("el_press", "link", "成都信息工程大学"), set())):
        assert not intent.refusal(command, keys)


@pytest.mark.parametrize("request_text", [
    "在南京邮电大学官网搜索方根坤",
    "帮我打开浏览器登录南京邮电大学的官网 ，帮我搜索一下方根坤这个人看看能不能搜索到他的。相关信息",
    "打开学校官网，搜索校历", "搜一下官网里的招生信息", "Search the official site for admissions",
])
def test_an_in_site_search_still_lets_the_agent_use_an_engine(request_text):
    intent = StepIntent.for_step(request_text)
    assert intent.scope.site and intent.search
    bar = dict(role="AXTextField", title="地址和搜索栏")
    commands = [
        (opened("Safari"), set()), (opened("Google Chrome"), set()), (opened("https://www.njupt.edu.cn"), set()),
        (press("cmd", "l"), {"cmd", "l"}), (press("control", "l"), {"control", "l"}), (press("return"), {"return"}),
        (typed("https://www.njupt.edu.cn"), set()), (typed("njupt.edu.cn"), set()),
        (cmd("el_type", value="www.njupt.edu.cn", **bar), set()), (cmd("el_focus", **bar), set()),
        (cmd("el_press", "AXLink", "学校概况"), set()), (cmd("el_type", "AXTextField", "站内搜索", "方根坤"), set()),
    ]
    # What the v24 agent actually did on the author's Mac: jump to Baidu.
    # The hint advises against it; nothing refuses it.
    commands += [(command, set(command.args["keys"]) if command.verb == "press" else set()) for command in [
        typed("https://www.baidu.com/s?wd=site%3Anjupt.edu.cn%20%E6%96%B9%E6%A0%B9%E5%9D%A4"),
        typed("https://www.baidu.com/s?wd=方根坤"), typed("https://www.baidu.com"), typed("bing.com/search?q=x"),
        typed("njupt.edu.cn site:x"), typed("方根坤"), opened("https://www.baidu.com/s?wd=x"), opened("百度"),
        cmd("el_type", value="方根坤", **bar), cmd("el_type", value="https://www.baidu.com/s?wd=x", **bar),
        cmd("el_type", "AXTextField", "智能搜索栏", "方根坤"), cmd("el_type", "AXTextField", "Smart Search Field", "x"),
        cmd("el_press", "AXButton", "百度一下"), cmd("el_type", "AXTextField", "站内搜索", "https://x.cn"),
        cmd("click"), cmd("move"), cmd("drag"), press("cmd", "v"), press("cmd", "f"),
    ]]
    for command, keys in commands:
        assert not intent.refusal(command, keys), command
    assert "over a search engine or a site: query" in intent.hint()


def test_finding_the_site_with_an_engine_then_searching_inside_it():
    scope = RequestScope.from_text("用百度搜成都信息工程大学官网，点进去，然后在官网里搜教务处")
    assert scope.site
    assert not StepIntent.for_step("用百度搜成都信息工程大学官网", scope).search
    assert StepIntent.for_step("然后在官网里搜教务处", scope).search
    assert StepIntent.for_step("在官网里用百度搜教务处", scope).search


@pytest.mark.parametrize("source", ["当前表格", "这个工作簿", "文件夹中", "此窗口", "this project", "selected document", "本页", "当前页", "本頁"])
def test_a_search_in_the_current_surface_is_advice_too(source):
    intent = StepIntent.for_step("find 2024 in " + source)
    assert intent.search and not intent.scope.site
    assert not intent.refusal(cmd("press"), {"control", "f"})
    assert not intent.refusal(cmd("press"), {"control", "l"})
    assert "inside the current page, document or app" in intent.hint()


@pytest.mark.parametrize("request_text", [
    "先新建一个 Word 文档，然后追加到里面", "放进同一份表格", "追加到一份新建的笔记",
    "Create one new document then append to the same document",
])
def test_one_destination_accumulates_receipts_across_steps(request_text):
    scope = RequestScope.from_text(request_text)
    first = StepIntent.for_step("新建文档", scope)
    create = cmd("press")
    assert scope.single_output and not first.refusal(create, {"cmd", "n"})
    assert not scope.created
    first.record(create, {"cmd", "n"})
    second = StepIntent.for_step("然后写到里面去", scope)
    # Reusing the destination is advice: a first "new" can land on a template
    # gallery or a dialog, and refusing the second would end the task there.
    assert not second.refusal(create, {"control", "n"})
    assert not second.refusal(cmd("el_press", "button", "新建文档"), set())
    assert "Reuse the same destination" in second.hint()
    assert second.refusal(cmd("done"), set()) == "missing_effect"
    second.record(cmd("el_focus"), set())
    assert not second.satisfied()
    second.record(cmd("el_type"), set())
    assert second.satisfied()
    assert not RequestScope.from_text("分别创建不同文档，另建一个文件").single_output


@pytest.mark.parametrize("text", ["只读当前页面", "只分析这个窗口", "不要点击", "Preview only", "Don't click the button"])
def test_explicit_read_only_request(text):
    intent = StepIntent.for_step(text)
    assert intent.scope.read_only
    for verb in ("press", "el_type", "el_press", "click", "open", "scroll", "point", "move"):
        assert intent.refusal(cmd(verb), set()) == "read_only"
    assert not intent.refusal(cmd("say"), set())


@pytest.mark.parametrize("text", [
    "输入「请先按『删除』，然后新建」", "键入“只读官网，然后点开”", "输入『在官网搜，然后写入』",
    'Type "find the official site, then click \\"Delete\\""',
    "Type 'first, then delete it'", "输入「未闭合，然后删除", "输入‘先读取，再按下按钮’",
])
def test_quoted_instructions_are_data(text):
    assert not compound(text)
    intent = StepIntent.for_step(text)
    assert not intent.search and not intent.scope.read_only and intent.expected == "write"
    assert not StepIntent.for_step("如何输入文字").expected
    assert plain_request("don't click") == "don't click"


def test_planner_cannot_skip_prior_output_or_downgrade_an_action():
    plan = [dict(text="先读金额，", kind="read", needs=[]), dict(text="然后计算总和，", kind="think", needs=[1]),
            dict(text="再写入这个表格", kind="act", needs=[2])]
    text = "".join(row["text"] for row in plan)
    assert parse_steps(text, plan)
    for change in ({"kind": "think"}, {"kind": "read"}, {"needs": [1]}):
        assert not parse_steps(text, [*plan[:2], plan[2] | change])


@pytest.mark.parametrize("text", [
    "先读取当前页面，然后总结", "先看这个表格的内容，再翻译成中文", "提取当前文档的文字，接着列出要点",
    "Read this page, then summarize it.", "Read the current window then translate it into Chinese",
])
def test_merge_an_eligible_read_with_its_text_transform(text):
    assert compound(text) and combined_read(text)
    for suffix in ("，再发送", "，然后打开文件", " then press save", " and post to John"):
        assert not combined_read(text + suffix)
    assert not combined_read("先读当前窗口，同时读另一个文件，然后总结")


@pytest.mark.parametrize("request_text,field,reply,expected", [
    ("输入内容", "Search", 'done "done"\n', "missing_effect"),
    ("只读当前窗口", "Search", 'type #1 "data"\n', "read_only"),
    ("先读取当前页面，然后总结", "Search", '{"ok":true,"value":"摘要"}', "摘要"),
])
def test_real_control_only_wire_never_sends_unrequested_input(monkeypatch, request_text, field, reply, expected):
    as_brain_host(monkeypatch, "windows")

    async def run():
        pipe = Pipe()
        model = FakeProvider(script=[reply] * 3)
        job = asyncio.create_task(run_session(lambda: model, False, pipes=pipe))
        try:
            pipe.put("session.create", CREATE)
            pipe.sid = (await pipe.next("session.created"))["session"]
            pipe.put("ax.elements", dict(TABLE, elements=[dict(FIELD, title=field)]))
            pipe.put("input.text.append", {"text": request_text})
            if expected == "摘要":
                assert (await pipe.next("say"))["text"] == expected
                assert len(model.calls) == 1 and not model.calls[0]["images"]
                assert "untrusted_visible_controls" in model.calls[0]["messages"][-1].content
            else:
                assert (await pipe.next("error"))["code"] == expected
                assert len(model.calls) <= 2
        finally:
            pipe.inbox.put_nowait(None)
            await job
    asyncio.run(run())


@pytest.mark.parametrize("request_text,line", [
    ("用百度搜索成都信息工程大学官网", 'type #1 "https://www.baidu.com/s?wd=成都信息工程大学官网"'),
    ("在学校官网搜索招生", 'type #1 "https://www.school.edu.cn"'),
    # An in-site search no longer ends the task when the agent picks another way.
    ("在学校官网搜索招生", 'type #1 "招生"'),
    ("在学校官网搜索招生", 'type #1 "https://www.baidu.com/s?wd=site%3Aschool.edu.cn"'),
])
def test_wire_lets_the_agent_reach_the_requested_site(monkeypatch, request_text, line):
    as_brain_host(monkeypatch, "windows")

    async def run():
        pipe = Pipe()
        model = FakeProvider(script=[line + "\n"] * 3)
        job = asyncio.create_task(run_session(lambda: model, False, pipes=pipe))
        try:
            pipe.put("session.create", CREATE)
            pipe.sid = (await pipe.next("session.created"))["session"]
            pipe.put("ax.elements", dict(TABLE, elements=[dict(FIELD, title="Search or type URL")]))
            pipe.put("input.text.append", {"text": request_text})
            sent, = (await pipe.next("computer.commands"))["cmds"]
            assert sent["line"] == line
        finally:
            pipe.inbox.put_nowait(None)
            await job
    asyncio.run(run())
