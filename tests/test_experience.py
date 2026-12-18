"""Tests for P2 verified semantic path learning, detour pruning, privacy, and CLI."""

from __future__ import annotations

import asyncio
import json
import os
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock

from freefall.cli import main as cli_main
from freefall.config import Config, load_config
from freefall.experience import (
    ExperienceStore,
    HINT_END,
    HINT_START,
    SemanticStep,
    normalize_intent,
    prune_detours,
)
from freefall.providers.fake import FakeProvider
from freefall.server.session import Session
from freefall.types import Frame


def test_detour_pruning_collapses_wrong_turn_into_direct_path():
    trace = [
        SemanticStep("press_control", "button", "公众号", "s_search", "s_official", observed=True, reversible=True),
        SemanticStep("press_control", "button", "返回", "s_official", "s_search", observed=True, reversible=True),
        SemanticStep("press_control", "tab", "群聊", "s_search", "s_groups", observed=True, reversible=True),
        SemanticStep("focus_control", "field", "搜索", "s_groups", "s_focused", observed=True, reversible=True),
        SemanticStep("type_field", "field", "搜索", "s_focused", "s_typed", observed=True, reversible=False),
    ]
    pruned = prune_detours(trace)
    assert [(s.op, s.label) for s in pruned] == [
        ("press_control", "群聊"),
        ("focus_control", "搜索"),
        ("type_field", "搜索"),
    ]


def test_detour_pruning_refuses_loop_containing_non_reversible_write_or_risky_label():
    # A write inside a loop cannot be treated as undone by returning to the previous state.
    write_loop = [
        SemanticStep("type_field", "field", "关键词", "s0", "s1", observed=True, reversible=False),
        SemanticStep("press_control", "button", "返回", "s1", "s0", observed=True, reversible=True),
        SemanticStep("press_control", "button", "搜索", "s0", "s2", observed=True, reversible=True),
    ]
    assert prune_detours(write_loop) == ()

    # Risky buttons (send/delete/pay) are never memorized.
    risky_trace = [
        SemanticStep("press_control", "button", "搜索", "s0", "s1", observed=True, reversible=True),
        SemanticStep("press_control", "button", "发送", "s1", "s2", observed=True, reversible=True),
    ]
    assert prune_detours(risky_trace) == ()

    # Unobserved step refuses learning.
    unobserved = [
        SemanticStep("press_control", "button", "搜索", "s0", "s1", observed=False, reversible=True),
    ]
    assert prune_detours(unobserved) == ()


def test_normalize_intent_strips_private_quotes_emails_urls_and_digits():
    raw = '在微信群「研发机密群」里找 "Alice Secret" 发给 bob@example.com https://secret.example/x?k=1 编号 998877'
    norm = normalize_intent(raw)
    for secret in ("研发机密群", "Alice Secret", "bob@example.com", "secret.example", "998877"):
        assert secret not in norm
    assert "<arg>" in norm and "<email>" in norm and "<url>" in norm and "<num>" in norm


def test_store_gates_permissions_and_cross_argument_matching(tmp_path):
    store = ExperienceStore.in_data_dir(tmp_path)
    trace = [
        SemanticStep("press_control", "tab", "群聊", "s0", "s1", observed=True, reversible=True),
        SemanticStep("type_field", "field", "搜索", "s1", "s2", observed=True, reversible=False),
    ]
    # Dry-run, unverified, non-user, or disabled never persist anything.
    assert store.learn(app="Practice", request='查找「春游」', trace=trace, verified=False, user_task=True, dry_run=False) is None
    assert store.learn(app="Practice", request='查找「春游」', trace=trace, verified=True, user_task=False, dry_run=False) is None
    assert store.learn(app="Practice", request='查找「春游」', trace=trace, verified=True, user_task=True, dry_run=True) is None
    assert store.learn(app="Practice", request='查找「春游」', trace=trace, verified=True, user_task=True, dry_run=False, enabled=False) is None
    assert not store.path.exists()

    saved = store.learn(app="Practice.app", request='查找「春游机密」', trace=trace, verified=True, user_task=True, dry_run=False)
    assert saved is not None and saved.uses == 1
    if os.name == "posix":
        assert (store.path.stat().st_mode & 0o777) == 0o600
    disk_text = store.path.read_text(encoding="utf-8")
    assert "春游机密" not in disk_text

    # Same app + different quoted parameter matches the normalized template.
    hint = store.hint_for("Practice", '查找「秋游计划」')
    assert hint is not None and HINT_START in hint and HINT_END in hint
    assert 'press tab "群聊"' in hint and 'type current value into field "搜索"' in hint
    # Different app never gets the hint.
    assert store.hint_for("OtherApp", '查找「秋游计划」') is None
    # Disabled never emits a hint.
    assert store.hint_for("Practice", '查找「秋游计划」', enabled=False) is None

    # Forget & clear controls.
    assert store.forget(saved.id) is True
    assert store.list() == []
    store.learn(app="Practice", request='查找「A」', trace=trace, verified=True, user_task=True, dry_run=False)
    assert store.clear() == 1 and store.list() == []


def test_cwd_config_cannot_override_experience_paths(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    (tmp_path / "freefall.toml").write_text("experience_paths = false\n", encoding="utf-8")
    cfg = load_config()
    assert cfg.experience_paths is True


def test_cli_paths_list_forget_and_clear(tmp_path, capsys):
    cfg_file = tmp_path / "cfg.toml"
    data_dir = tmp_path / "data"
    cfg_file.write_text(f'data_dir = "{data_dir.as_posix()}"\n', encoding="utf-8")
    store = ExperienceStore.in_data_dir(data_dir)
    trace = [SemanticStep("press_control", "button", "查看结果", "s0", "s1", observed=True, reversible=True)]
    saved = store.learn(app="Practice", request="看结果", trace=trace, verified=True, user_task=True, dry_run=False)
    assert saved is not None

    assert cli_main(["paths", "--config", str(cfg_file), "--json", "list"]) == 0
    payload = json.loads(capsys.readouterr().out)
    assert payload["ok"] is True and len(payload["paths"]) == 1 and payload["paths"][0]["id"] == saved.id

    assert cli_main(["paths", "--config", str(cfg_file), "forget", saved.id]) == 0
    assert "Forgot" in capsys.readouterr().out
    assert store.list() == []

    store.learn(app="Practice", request="看结果", trace=trace, verified=True, user_task=True, dry_run=False)
    assert cli_main(["paths", "--config", str(cfg_file), "--json", "clear"]) == 0
    assert json.loads(capsys.readouterr().out)["cleared"] == 1


def test_session_learns_from_verified_user_task_and_injects_hint_next_time(tmp_path, monkeypatch):
    import freefall.server.session as sess_mod

    class ScriptedRealProvider(FakeProvider):
        def __init__(self, script):
            super().__init__(model="real-mock", script=script)
            self.name = "openai:mock-test"  # non-scripted vendor so Session treats it as a real model

    providers = [
        ScriptedRealProvider(['press #1\ntype #2 "春游"\ndone "searched"\n']),
        ScriptedRealProvider(['done "ok"\n']),
    ]
    created: list[ScriptedRealProvider] = []

    def fake_get_provider(spec, cfg):
        p = providers.pop(0)
        created.append(p)
        return p

    monkeypatch.setattr(sess_mod, "get_provider", fake_get_provider)

    async def run():
        cfg = Config(provider="openai:mock-test", decider="fake", data_dir=str(tmp_path), experience_paths=True)
        s = Session(cfg)
        s.ws = SimpleNamespace()
        s.local = False
        s.modes = {"dry-run", "background"}
        s.mode = "background"
        s.target_app = "Practice"
        s.memory = "recent task memory enabled"
        s.emit = AsyncMock()
        s.ring.push(Frame(b"\xff\xd8f1", 800, 600, s.clock.now()), seq=1)
        s.elements.receive(
            {
                "table": "t1",
                "frame_seq": 1,
                "frame": [800, 600],
                "elements": [
                    {"n": 1, "role": "AXTab", "title": "群聊", "x": 10, "y": 10, "w": 60, "h": 24},
                    {"n": 2, "role": "AXTextField", "title": "搜索", "x": 10, "y": 50, "w": 160, "h": 24},
                ],
            }
        )

        async def fake_request(key, kind, timeout, **data):
            if kind == "computer.commands":
                seq = s.ring.seq + 1
                s.ring.push(Frame(f"\xff\xd8f{seq}".encode(), 800, 600, s.clock.now() + 0.01, changed=True), seq=seq)
                s.elements.receive(
                    {
                        "table": f"t{seq}",
                        "frame_seq": seq,
                        "frame": [800, 600],
                        "elements": [
                            {"n": 1, "role": "AXTab", "title": "群聊", "x": 10, "y": 10, "w": 60, "h": 24},
                            {"n": 2, "role": "AXTextField", "title": "搜索", "x": 10, "y": 50, "w": 160, "h": 24, "value": f"step{seq}"},
                        ],
                    }
                )
                return {"ok": True, "at": s.clock.now()}
            return None

        s.request = fake_request
        try:
            await s.start('查找「春游」', user=True)
            await s.job
            learned = s.experience.list()
            assert len(learned) == 1
            assert "春游" not in Path(s.experience.path).read_text(encoding="utf-8")
            assert [(st.op, st.label) for st in learned[0].steps] == [
                ("press_control", "群聊"),
                ("type_field", "搜索"),
            ]

            # Second similar task with a different quoted parameter receives the advisory shortcut hint.
            await s.start('查找「秋游」', user=True)
            await s.job
            second_prompt = created[1].calls[0]["messages"][1].content
            assert HINT_START in second_prompt and 'press tab "群聊"' in second_prompt
        finally:
            await s.close()

    asyncio.run(run())


def test_privacy_redacts_cjk_adjacent_digits_paths_and_refuses_unquoted_messages(tmp_path):
    assert normalize_intent("查询订单12345678的物流状态") == "查询订单<num>的物流状态"
    assert "12345678" not in normalize_intent("查询订单12345678的物流状态")
    sample_path = "/" + "Users/" + "alice/secret.txt"
    assert "alice" not in normalize_intent(f"打开 {sample_path} 查看")
    assert "secret.txt" not in normalize_intent("打开 ~/secret.txt 查看")

    store = ExperienceStore.in_data_dir(tmp_path)
    trace = [SemanticStep("press_control", "button", "搜索", "s0", "s1", observed=True, reversible=True)]
    for private_req in (
        "给张三发消息说明天上午九点开会",
        "给王五发邮件汇报进度",
        "发微信给李四说下午见",
        "send a message to Alice saying meet at 9",
        "email Bob about quarterly revenue",
    ):
        assert store.learn(app="Practice", request=private_req, trace=trace, verified=True, user_task=True, dry_run=False) is None
    assert not store.path.exists()

    # Step labels carrying phone numbers or emails are refused too.
    phone_trace = [SemanticStep("press_control", "button", "13800138000", "s0", "s1", observed=True, reversible=True)]
    assert store.learn(app="Practice", request="查看联系人", trace=phone_trace, verified=True, user_task=True, dry_run=False) is None


def test_memory_clear_paths_and_experience_io_errors_do_not_fail_completed_task(tmp_path, monkeypatch):
    import freefall.server.session as sess_mod

    class ScriptedRealProvider(FakeProvider):
        def __init__(self, script):
            super().__init__(model="real-mock", script=script)
            self.name = "openai:mock-test"

    monkeypatch.setattr(sess_mod, "get_provider", lambda spec, cfg: ScriptedRealProvider(['press #1\ndone "ok"\n']))

    async def run():
        cfg = Config(provider="openai:mock-test", decider="fake", data_dir=str(tmp_path), experience_paths=True)
        s = Session(cfg)
        s.ws = SimpleNamespace()
        s.local = False
        s.modes = {"dry-run", "background"}
        s.mode = "background"
        s.target_app = "Practice"
        s.memory = "recent task memory enabled"
        emitted = []

        async def record_emit(kind, **data):
            emitted.append((kind, data))

        s.emit = record_emit
        s.ring.push(Frame(b"\xff\xd8f1", 800, 600, s.clock.now()), seq=1)
        s.elements.receive(
            {
                "table": "t1",
                "frame_seq": 1,
                "frame": [800, 600],
                "elements": [{"n": 1, "role": "AXTab", "title": "群聊", "x": 10, "y": 10, "w": 60, "h": 24}],
            }
        )

        # Seed a stored path and verify disabling memory keeps disk file while clear_paths wipes it.
        trace = [SemanticStep("press_control", "tab", "群聊", "s0", "s1", observed=True, reversible=True)]
        assert s.experience.learn(app="Practice", request="看群聊", trace=trace, verified=True, user_task=True, dry_run=False) is not None
        await s.receive(json.dumps({"type": "memory.set", "data": {"text": ""}}))
        assert len(s.experience.list()) == 1
        await s.receive(json.dumps({"type": "memory.set", "data": {"text": "", "clear_paths": True}}))
        assert s.experience.list() == [] and not s.experience.path.exists()

        # Simulate disk-full OSError inside learn() and hint_for(): completed task must still succeed without error event.
        s.memory = "recent task memory enabled"

        def explode(*args, **kwargs):
            raise OSError("No space left on device")

        monkeypatch.setattr(s.experience, "hint_for", explode)
        monkeypatch.setattr(s.experience, "learn", explode)

        async def fake_request(key, kind, timeout, **data):
            if kind == "computer.commands":
                seq = s.ring.seq + 1
                s.ring.push(Frame(f"\xff\xd8f{seq}".encode(), 800, 600, s.clock.now() + 0.01, changed=True), seq=seq)
                return {"ok": True, "at": s.clock.now()}
            return None

        s.request = fake_request
        try:
            await s.start("切到群聊", user=True)
            await s.job
            assert not any(kind == "error" for kind, _ in emitted)
            assert any(kind == "task.updated" and data.get("state") == "done" for kind, data in emitted)
        finally:
            await s.close()

    asyncio.run(run())
