"""Approval regressions for live sessions with every optional prompt disabled."""
import asyncio
from unittest.mock import AsyncMock

import pytest

from freefall.commands import Command, parse_line
from freefall.decide.fake import FakeDecider
from freefall.decide.local import risky
from freefall.safety.gate import SafetyGate


@pytest.mark.parametrize("title", [
    "btnSendMessage", "confirmDeleteAccount", "PAY_now", "btnSubmit2", "logOut", "clearAll",
    "立即Ｐａｙ款", "帳號註銷", "轉帳", "轉賬", "汇款", "發佈到頻道", "DELETEFile", "清空回收站",
    "消除後解除安裝", "永久刪除", "清空客户记录", "群發", "清空表单", "清空搜索记录", "清空搜尋歷史", "wireTransfer", "signOut",
])
def test_a_low_score_cannot_waive_protected_named_actions(title):
    assert risky(title)
    gate = SafetyGate(FakeDecider({"risk": 0}), live=True, confirmations=False)
    command = Command("el_press", {"element": {"role": "AXButton", "id": title}}, "press #3")
    assert asyncio.run(gate.check(command)).action == "deny"


@pytest.mark.parametrize("name", [
    "清空搜索", "清空篩選", "清空搜尋", "clearSearch", "clear filters", "Search",
    "sender", "shipmentHistoryListView", "formatting", "posture",
])
def test_search_reset_and_lookalikes_stay_available(name):
    assert not risky(name)


@pytest.mark.parametrize("gesture", ["click 3 5", "double 5 7", "drag 4 6 10 11", "hold mouse"])
def test_each_visual_approval_is_consumed_once_even_if_the_assessment_is_reused(gesture):
    async def run():
        decision = AsyncMock(side_effect=[True, False, TimeoutError(), "true"])
        gate = SafetyGate(FakeDecider({"risk": 0}), live=True, confirmations=False, confirm=decision)
        cmd = parse_line(gesture)
        assessment = await gate.assess(cmd)
        results = [(await gate.finalize(cmd, assessment)).action for _ in range(4)]
        assert decision.await_count == 4 and results == ["allow", "deny", "deny", "deny"]
    asyncio.run(run())


@pytest.mark.parametrize("protected", [
    {"subrole": "AXSecureTextField"}, {"password": True}, {"title": "密碼"}, {"role": "PasswordBox"},
    {"isPassword": True}, {"secure": True}, {"is_password": True},
])
def test_secure_elements_do_not_reach_a_decider_or_confirmation(protected):
    decider = FakeDecider({"risk": 0})
    consent = AsyncMock(return_value=True)
    gate = SafetyGate(decider, live=True, confirmations=False, confirm=consent)
    field = {"role": "AXTextField", "title": "Name", **protected}
    for verb in ("el_press", "el_focus", "el_type", "el_point"):
        cmd = Command(verb, {"element": field, "text": "example"}, "control #1")
        assert asyncio.run(gate.check(cmd)).action == "deny"
    assert not decider.calls and not consent.await_count


def test_moderate_model_caution_waiver_is_limited_to_named_low_risk_fields():
    field = {"role": "AXTextField", "title": "Search"}
    cmd = Command("el_type", {"element": field, "text": "example"}, 'type #1 "example"')
    gate = SafetyGate(FakeDecider({"risk": 3}), live=True, fast_path=False, confirmations=False)
    assert "confirmations off" in asyncio.run(gate.check(cmd)).reason
    for title in ("Pay", "ConfirmDelete", "清空表单"):
        field["title"] = title
        assert asyncio.run(gate.check(cmd)).action == "deny"
