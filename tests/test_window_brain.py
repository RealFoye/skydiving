"""Shared planning tests. No target app, mic, desktop, key or cloud provider."""
import asyncio
import base64
import io
import json
from types import SimpleNamespace

import pytest
from PIL import Image
from websockets.asyncio.client import connect
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server import Hub, portable, window


@pytest.mark.parametrize("provider, key, url", [
    ("DeepSeek", "fixture", "https://api.deepseek.com"),
    ("OpenRouter", "fixture", "https://openrouter.ai/api/v1"),
    ("Ollama", "", "http://127.0.0.1:11434/v1"),
    ("LmStudio", "", "http://127.0.0.1:1234/v1"),
])
def test_bundled_provider_endpoints(provider, key, url):
    factory = portable.factory_for({"provider": provider, "key": key, "model": "abc/model:1.2"})
    instance = factory()
    assert instance.base_url == url and instance.model == "abc/model:1.2"
    assert instance.headers().get("authorization") == ("Bearer fixture" if key else None)
    assert factory() is not instance


@pytest.mark.parametrize("change", [
    {"provider": "Other"}, {"provider": "Ollama"}, {"provider": "LmStudio"},
    {"key": ""}, {"key": "fixture\nheader"}, {"key": "x" * 1025},
    {"model": "fixture"}, {"model": "sk-synthetic"}, {"model": "https://example.com"},
    {"model": "abc\nid"}, {"model": "x" * 129}, {"base_url": "https://example.com"},
])
def test_bundled_provider_rejects_invalid_setup(change):
    with pytest.raises(ValueError):
        portable.factory_for({"provider": "DeepSeek", "key": "fixture", "model": "abc", **change})


@pytest.mark.parametrize("data", [b"", b"abc", b"abcde\n", b"\xff\n"])
def test_private_pipe_requires_bounded_utf8_lines(monkeypatch, data):
    monkeypatch.setattr(portable.sys, "stdin", SimpleNamespace(buffer=io.BytesIO(data)))
    with pytest.raises(ValueError):
        portable.read_frame(5)


def wire(turn=1, goal="在空框内输入周五", jpeg=None, history=None):
    return json.dumps({"turn": turn, "state": {
        "goal": goal, "mode": "act", "history": history or [],
        "controls": [{"id": 1, "kind": "field", "name": "主题"}],
    }, "jpeg": jpeg})


def test_bundled_main_negotiates_and_plans_over_private_pipes(monkeypatch):
    config = {"provider": "DeepSeek", "key": "private-fixture", "model": "fixture-model"}
    request = json.loads(wire())
    request["state"]["capabilities"] = {"fill": [1], "guide": [1]}
    decision = {"op": "finish", "text": "核对完成"}
    fake = FakeProvider(script=[json.dumps(decision, ensure_ascii=False)])
    payload = "".join(json.dumps(x, ensure_ascii=False) + "\n" for x in [config, request])
    output = io.BytesIO()
    monkeypatch.setattr(portable, "DeepSeekProvider", lambda *_: fake)
    monkeypatch.setattr(portable.sys, "stdin", SimpleNamespace(buffer=io.BytesIO(payload.encode())))
    monkeypatch.setattr(portable.sys, "stdout", SimpleNamespace(buffer=output))
    asyncio.run(portable.main())
    assert [json.loads(line) for line in output.getvalue().splitlines()] == [
        {"window": 2, "images": True}, {"turn": 1, "decision": decision},
    ]
    assert "private-fixture" not in repr(fake.calls)


def test_one_window_text_and_image_session(monkeypatch):
    async def run():
        scripts = ['{"op":"fill","id":1,"text":"周五"}', '{"op":"finish","text":"已核对"}']
        m = FakeProvider(script=scripts)
        monkeypatch.setattr(window, "get_provider", lambda *_: m)
        buf = io.BytesIO()
        Image.new("RGB", (8, 8), "white").save(buf, "JPEG")
        jpeg = base64.b64encode(buf.getvalue()).decode()
        hub = Hub(Config(provider="fake", decider="fake"))
        async with serve(hub.websocket, "127.0.0.1", 0) as server:
            url = f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}/v1/window"
            async with connect(url) as ws:
                assert json.loads(await ws.recv()) == {"window": 1}
                for turn, history in enumerate([[], ["verified"]], 1):
                    await ws.send(wire(turn, jpeg=jpeg, history=history))
                    assert json.loads(await ws.recv()) == {"turn": turn, "decision": json.loads(scripts[turn-1])}
            assert not hub.sessions
            async with connect(url) as ws:
                await ws.recv()
                await ws.send(wire(2))
                with pytest.raises(ConnectionClosed):
                    await ws.recv()
        assert [c["images"] for c in m.calls] == [1, 1]
        assert "verified" in m.calls[-1]["messages"][1].content
    asyncio.run(run())


def test_tab_and_checkbox_preserve_the_same_connection(monkeypatch):
    async def run():
        decisions = [{"op": "tab", "id": 1}, {"op": "check", "id": 2, "checked": True},
                     {"op": "finish", "text": "请核对结果"}]
        m = FakeProvider(script=[json.dumps(d) for d in decisions])
        monkeypatch.setattr(window, "get_provider", lambda *_: m)
        hub = Hub(Config(provider="fake", decider="fake"))
        async with serve(hub.websocket, "127.0.0.1", 0) as server:
            url = f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}/v1/window"
            async with connect(url) as ws:
                assert json.loads(await ws.recv()) == {"window": 1}
                for turn, decision in enumerate(decisions, 1):
                    data = json.loads(wire(turn, goal="配置选项", history=["verified"] * (turn - 1)))
                    data["state"]["controls"] = [{"kind": "tab", "id": 1, "name": "设置"},
                                                 {"kind": "checkbox", "id": 2, "name": "标记重点"}]
                    await ws.send(json.dumps(data))
                    assert json.loads(await ws.recv()) == {"turn": turn, "decision": decision}
                with pytest.raises(ConnectionClosed):
                    await ws.recv()
        assert len(m.calls) == 3
    asyncio.run(run())


def test_window_negotiation_and_per_turn_limits(monkeypatch):
    async def run():
        m = FakeProvider(script=['{"op":"fill","id":1,"text":"会议"}',
                                 '{"op":"fill","id":1,"text":"改写"}'])
        monkeypatch.setattr(window, "get_provider", lambda *_: m)
        hub = Hub(Config(provider="fake", decider="fake"))
        async with serve(hub.websocket, "127.0.0.1", 0) as server:
            url = f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}/v1/window"
            extension = {"X-Skydiving-Window": "2"}
            async with connect(url, additional_headers=extension) as ws:
                assert json.loads(await ws.recv()) == {"window": 2, "images": True}
                data = json.loads(wire())
                data["state"]["capabilities"] = {"fill": [1], "guide": [1]}
                await ws.send(json.dumps(data))
                assert json.loads(await ws.recv())["decision"]["op"] == "fill"
                data["turn"] = 2
                data["state"]["history"] = ["verified"]
                data["state"]["capabilities"] = {"guide": [1]}
                await ws.send(json.dumps(data))
                with pytest.raises(ConnectionClosed):
                    await ws.recv()
            assert len(m.calls) == 2
            assert json.loads(m.calls[0]["messages"][1].content)["capabilities"]["fill"] == [1]
            m.supports_images = False
            async with connect(url, additional_headers=extension) as ws:
                assert json.loads(await ws.recv()) == {"window": 2, "images": False}
                await ws.send(wire())
                with pytest.raises(ConnectionClosed):
                    await ws.recv()
            async with connect(url) as ws:
                assert await ws.recv() == '{"window":1}'
            assert len(m.calls) == 2
    asyncio.run(run())


def test_window_rejects_expanded_scope_and_unknown_actions():
    state = json.loads(wire())["state"]
    for bad in ({"click": [1]}, {"fill": [0]}, {"fill": [True]}, {"fill": [1, 1]},
                {"external": [1]}, {"fill": [2]}, {"fill": "1"}, {"fill": []}, None):
        with pytest.raises(ValueError):
            window.validate_capabilities(dict(state, capabilities=bad), 1)
    for mode, turn in (("guide", 1), ("act", 7)):
        with pytest.raises(ValueError):
            window.validate_capabilities(dict(state, capabilities={"fill": [1]}, mode=mode), turn)
    only_guide = dict(state, mode="guide", capabilities={"guide": [1]})
    for bad in ({"op": "fill", "id": 1}, {"op": "guide", "id": True}, {"op": "exec"}, {"op": "finish"}):
        with pytest.raises(ValueError):
            window.validate_proposal(only_guide, bad)
    window.validate_proposal(only_guide, {"op": "answer", "text": "你好"})
    window.validate_proposal(only_guide, {"op": "guide", "id": 1, "text": "看这里"})


def test_invalid_state_and_image_rejected():
    assert not window.decode(wire(), 1)[1]
    for bad in (wire(jpeg="YWJj"), wire(goal=""), wire(2), wire(history=["x"]), wire().replace("field", "open")):
        with pytest.raises((ValueError, OSError)):
            window.decode(bad, 1)


def test_dependencies_use_both_parallel_results(monkeypatch):
    async def run():
        parts = ["先写主题，", "同时写提示，", "再把两者合并"]
        goal = "".join(parts)
        steps = [dict(text=p, kind="think", needs=[1, 2] if i == 2 else []) for i, p in enumerate(parts)]
        active = set()
        both = asyncio.Event()

        async def reply(model, prompt, data, **kwargs):
            if prompt == window.PLAN:
                return steps
            task = json.loads(data)
            i = parts.index(task["step"])
            if i < 2:
                active.add(i)
                if len(active) == 2:
                    both.set()
                await asyncio.wait_for(both.wait(), 1)
            else:
                assert task["inputs"] == {"1": "结果0", "2": "结果1"}
            return {"ok": True, "value": f"结果{i}"}

        monkeypatch.setattr(window, "json_reply", reply)
        assert await window.prepare(object, goal, ()) == ("结果2", True)
        steps[0]["kind"] = "act"
        assert await window.prepare(object, goal, ()) == (None, False)
    asyncio.run(run())


def test_disconnect_cancels_planning(monkeypatch):
    async def run():
        began, ended = asyncio.Event(), asyncio.Event()

        async def stalled(*args):
            began.set()
            try:
                await asyncio.Event().wait()
            finally:
                ended.set()

        class Local:
            remote_address = ("127.0.0.1", 1)
            async def wait_closed(self):
                await began.wait()

        monkeypatch.setattr(window, "dialogue", stalled)
        await asyncio.wait_for(window.serve_window(Local(), None), 2)
        assert ended.is_set()
    asyncio.run(run())
