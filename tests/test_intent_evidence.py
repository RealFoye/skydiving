"""End-to-end intent checks with in-memory frames and a fake, counted wire."""

import asyncio
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest

from freefall.config import Config
from freefall.server.session import Session
from freefall.types import Frame


SCROLL = "scroll 400 300 0 -100"
EXPECTED = "已完成"


def item(role="AXStaticText", n=1, **attrs):
    return dict(n=n, role=role, x=10, y=10 + n * 20, w=160, h=20, **attrs)


def frame(session, seq, *, changed=True, at=None):
    now = session.clock.now() if at is None else at
    session.ring.push(Frame(b"frame", 800, 600, now, changed=changed), seq=seq)


def table(session, seq, elements, **options):
    data = dict(table=f"t{seq}", frame_seq=seq, frame=[800, 600], elements=elements)
    session.elements.receive({**data, **options})


def perform(before, after, *, lines=None, expected=EXPECTED, wait=True, on_command=None, mode="background"):
    async def run():
        session = Session(Config(provider="fake:demo", decider="fake"), ws=SimpleNamespace())
        session.modes = {"dry-run", "background"}
        session.mode = mode
        session.target_app = "Practice"
        session.emit = AsyncMock()
        sent = []

        async def request(key, kind, timeout, **data):
            if kind == "confirm.request":
                return True
            assert kind == "computer.commands"
            sent.append(data["cmds"][0]["line"])
            if on_command:
                return on_command(session, len(sent))
            frame(session, 2)
            table(session, 2, after)
            return {"ok": True}

        session.request = request
        frame(session, 1)
        if before is not None:
            table(session, 1, before)
        try:
            result = await session.call("act_intent", lines=lines or [SCROLL], expect_text=expected,
                                        wait_change=wait, timeout_s=0.1)
            return result, sent
        finally:
            await session.close()

    return asyncio.run(run())


def uncertain(result):
    assert result["verified"] is False
    assert result["matched"] is None
    assert result["reason"]


def test_an_old_result_plus_unrelated_screen_change_is_not_new_evidence():
    old = item("AXStatus", value=EXPECTED)
    result, sent = perform([old], [old, item("AXButton", n=2, title="Other")])
    assert result["changed"] is True
    uncertain(result)
    assert sent == [SCROLL]


@pytest.mark.parametrize("element", [
    item("AXButton", title=EXPECTED),
    item("button", value=EXPECTED),
    item("AXWindow", title=EXPECTED),
    item("AXHeading", title=EXPECTED),
    item("AXStaticText", title=EXPECTED),
    item("AXStaticText", label=EXPECTED),
    item("AXStaticText", title="Search", value="未" + EXPECTED),
    item("AXStaticText", title=EXPECTED, value=EXPECTED),
    item("AXSearchField", value=EXPECTED),
    item("AXTextField", value=EXPECTED),
    item("AXSecureTextField", value=EXPECTED),
    item("AXComboBox", value=EXPECTED),
    item("field", value=EXPECTED),
    item("OCRText", title=EXPECTED),
    item("AXStaticText", title="Password", value=EXPECTED),
    item("AXStaticText", id="verification-code", value=EXPECTED),
])
def test_names_inputs_ocr_and_protected_data_cannot_prove_the_result(element):
    result, sent = perform([], [element])
    uncertain(result)
    assert sent == [SCROLL]


def test_verified_readback_requires_a_new_unique_result_and_hides_adjacent_text():
    before = item(id="status", value="正在处理")
    after = item(id="status", value=EXPECTED + " 不应回传的相邻内容")
    result, sent = perform([before], [after])
    assert result["verified"] is True
    assert EXPECTED in result["matched"]
    assert "相邻内容" not in str(result)
    assert sent == [SCROLL]


def test_reordering_a_known_result_is_not_new_and_two_matches_are_ambiguous():
    old = item("AXStatus", id="result", value=EXPECTED)
    moved = item("AXStatus", n=2, id="result", value=EXPECTED)
    uncertain(perform([old], [moved])[0])
    uncertain(perform([], [old, item("AXStatus", n=2, id="other", value=EXPECTED)])[0])


@pytest.mark.parametrize("options", [
    {"frame_seq": 1}, {"frame_seq": 3}, {"frame": [600, 800]}, {"table": "t1"}, {"truncated": True},
])
def test_rejects_unsynchronized_reused_or_partial_tables(options):
    def update(s, _):
        frame(s, 2)
        table(s, 2, [item("AXStatus", value=EXPECTED)], **options)
        return {"ok": True}

    result, sent = perform([], None, on_command=update)
    uncertain(result)
    assert sent == [SCROLL]


def test_an_unchanged_receipt_only_advances_the_frame_number():
    def update(s, _):
        frame(s, 2)
        s.elements.receive(dict(table="t1", frame_seq=2, frame=[800, 600], unchanged=True))
        return {"ok": True}

    result, sent = perform([item("AXStatus", value=EXPECTED)], None, on_command=update)
    uncertain(result)
    assert sent == [SCROLL]


def test_target_change_invalidates_even_a_matching_result():
    def update(s, _):
        s.target_app = "Different"
        frame(s, 2)
        table(s, 2, [item("AXStatus", value=EXPECTED)])
        return {"ok": True}

    result, sent = perform([], None, on_command=update)
    uncertain(result)
    assert sent == [SCROLL]


def test_a_reused_element_number_does_not_rebind_the_action_to_another_target():
    button = item("AXButton", title="Check", id="original")
    other = item("AXButton", title="Check", id="other")
    result, sent = perform([button], [other, item("AXStatus", n=2, value=EXPECTED)], lines=["press #1"])
    uncertain(result)
    assert sent == ["press #1"]


def test_echo_of_typed_query_even_in_result_area_is_not_a_search_receipt():
    result, sent = perform([], [item("AXStatus", value=EXPECTED)], lines=[f'type "{EXPECTED}"'])
    uncertain(result)
    assert len(sent) == 1


@pytest.mark.parametrize("expected", [None, "", "  "])
def test_change_only_is_observable_but_not_verified(expected):
    result, sent = perform([], [], expected=expected)
    assert result["changed"] is True
    uncertain(result)
    assert sent == [SCROLL]


def test_partial_or_failed_batch_cannot_be_rescued_by_a_positive_readback():
    def update(s, count):
        frame(s, count + 1)
        table(s, count + 1, [item("AXStatus", value=EXPECTED)])
        return {"ok": count == 1, "error": "stale_target"}

    result, sent = perform([], None, lines=[SCROLL, SCROLL], on_command=update)
    uncertain(result)
    assert result["reason"] == "action_failed"
    assert len(sent) == 2


def test_intermediate_result_of_a_batch_does_not_verify_its_last_command():
    def update(s, count):
        if count == 1:
            frame(s, 2)
            table(s, 2, [item("AXStatus", value=EXPECTED)])
        return {"ok": True}

    result, sent = perform([], None, lines=[SCROLL, SCROLL], on_command=update)
    uncertain(result)
    assert len(sent) == 2


def test_query_only_client_cannot_supply_frame_bound_evidence():
    def update(s, _):
        s.capabilities.add("ax.query")
        frame(s, 2)
        return {"ok": True}

    # perform() refuses any additional wire request, in particular a fallback
    # query to an app that could have changed while commands were outstanding.
    result, sent = perform(None, None, on_command=update)
    uncertain(result)
    assert sent == [SCROLL]


def test_a_new_static_caption_by_itself_cannot_confirm_a_write():
    result, sent = perform([], [item(value=EXPECTED)], lines=["press return"])
    uncertain(result)
    assert len(sent) == 1


def test_changed_result_must_belong_to_the_same_control_even_with_the_same_number():
    before = item(id="first", value="Waiting")
    after = item(id="second", value=EXPECTED)
    result, sent = perform([before], [after], lines=["press return"])
    uncertain(result)
    assert len(sent) == 1


def test_status_value_update_on_same_named_control_is_valid_without_focus_move():
    before = item(id="result", value="Waiting")
    after = item(id="result", value=EXPECTED)
    result, sent = perform([before], [after], lines=["press return"])
    assert result["verified"] is True
    assert sent == ["press return"]


def test_same_pixels_may_have_fresh_accessibility_values_when_change_is_optional():
    def update(s, _):
        frame(s, 2, changed=False)
        table(s, 2, [item("AXStatus", value=EXPECTED)])
        return {"ok": True}

    result, sent = perform([], None, wait=False, on_command=update)
    assert result["verified"] is True and result["changed"] is False
    assert sent == [SCROLL]
    uncertain(perform([], None, wait=True, on_command=update)[0])


def test_a_delayed_table_can_complete_the_observation_without_reposting():
    def update(s, _):
        frame(s, 2)
        asyncio.get_running_loop().call_later(0.01, table, s, 2, [item("AXStatus", value=EXPECTED)])
        return {"ok": True}

    result, sent = perform([], None, on_command=update)
    assert result["verified"] is True
    assert sent == [SCROLL]


def test_dry_run_cannot_prove_an_effect():
    result, _ = perform([], [item("AXStatus", value=EXPECTED)], expected=None, mode="dry-run")
    assert result["dry_run"] is True
    uncertain(result)


def test_sensitive_values_are_never_inspected_even_before_an_action():
    class Guarded(dict):
        def get(self, key, default=None):
            if key == "value":
                pytest.fail("read from a protected or editable field")
            return super().get(key, default)

    async def run():
        session = Session(Config(provider="fake:demo", decider="fake"), ws=SimpleNamespace())
        session.target_app = "Practice"
        session.mode = "background"
        session.modes.add("background")
        session.emit = AsyncMock()

        def update(seq):
            frame(session, seq)
            table(session, seq, [])
            session.elements.latest.elements = {
                1: Guarded(item("AXSecureTextField")),
                2: Guarded(item("AXSearchField")),
                3: Guarded(item("AXStaticText", id="password")),
                4: Guarded(item("AXStaticText", secure=True)),
            }

        async def request(key, kind, timeout, **data):
            if kind == "confirm.request":
                return True
            assert kind == "computer.commands"
            update(2)
            return {"ok": True}

        session.request = request
        update(1)
        try:
            result = await session.call("act_intent", lines=[SCROLL], expect_text=EXPECTED, timeout_s=0.1)
            uncertain(result)
        finally:
            await session.close()

    asyncio.run(run())


def prepared():
    s = Session(Config(provider="fake:demo", decider="fake"), ws=SimpleNamespace())
    s.mode = "background"
    s.modes.add("background")
    s.target_app = "Practice"
    s.emit = AsyncMock()
    frame(s, 1)
    table(s, 1, [])
    return s


def test_change_while_waiting_for_approval_is_part_of_the_baseline():
    async def run():
        s = prepared()
        sent = []

        async def request(key, kind, timeout, **data):
            if kind == "confirm.request":
                frame(s, 2)
                table(s, 2, [item("AXStatus", value=EXPECTED)])
                return True
            assert kind == "computer.commands"
            sent.append(kind)
            assert s.ring.seq == 2
            frame(s, 3)
            table(s, 3, [item("AXStatus", value=EXPECTED)])
            return {"ok": True}

        s.request = request
        try:
            out = await s.call("act_intent", lines=["click 10 10"], expect_text=EXPECTED, timeout_s=0.1)
            uncertain(out)
            assert out["reason"] == "preexisting_text"
            assert len(sent) == 1
        finally:
            await s.close()

    asyncio.run(run())


def test_refused_confirmation_never_posts_or_checks_for_success():
    async def run():
        s = prepared()

        async def request(key, kind, timeout, **data):
            assert kind == "confirm.request"
            frame(s, 2)
            table(s, 2, [item("AXStatus", value=EXPECTED)])
            return False

        s.request = request
        try:
            out = await s.call("act_intent", lines=["click 10 10"], expect_text=EXPECTED, timeout_s=0.1)
            uncertain(out)
            assert out["reason"] == "action_failed"
        finally:
            await s.close()

    asyncio.run(run())


def test_one_session_cannot_consume_another_sessions_observation_or_callback():
    async def run():
        a, b = prepared(), prepared()
        posted = asyncio.Event()

        async def first(key, kind, timeout, **data):
            assert kind == "computer.commands"
            posted.set()
            await asyncio.sleep(0)
            frame(a, 2)
            table(a, 2, [item("AXStatus", value=EXPECTED)])
            return {"ok": True}

        async def second(key, kind, timeout, **data):
            assert kind == "computer.commands"
            await posted.wait()
            frame(b, 2)
            table(b, 2, [item("AXStatus", value="Waiting")])
            return {"ok": True}

        a.request, b.request = first, second
        try:
            yes, no = await asyncio.gather(
                a.call("act_intent", lines=[SCROLL], expect_text=EXPECTED, timeout_s=0.1),
                b.call("act_intent", lines=[SCROLL], expect_text=EXPECTED, timeout_s=0.1),
            )
            assert yes["verified"] is True
            uncertain(no)
            assert len(a.acted) == len(b.acted) == 1
        finally:
            await a.close()
            await b.close()

    asyncio.run(run())


def test_cancel_in_flight_removes_the_witness_and_does_not_replay():
    async def run():
        s = prepared()
        brain = s.brain()
        s.brain = lambda: brain
        posted = asyncio.Event()
        sent = []

        async def request(key, kind, timeout, **data):
            assert kind == "computer.commands"
            sent.append(kind)
            posted.set()
            await asyncio.Event().wait()

        s.request = request
        try:
            task = asyncio.create_task(s.call("act_intent", lines=[SCROLL], expect_text=EXPECTED))
            await asyncio.wait_for(posted.wait(), 1)
            assert brain.executor.before_post is not None
            await s.stop()
            with pytest.raises(ValueError, match="interrupted"):
                await task
            assert brain.executor.before_post is None
            assert len(sent) == 1
        finally:
            await s.close()

    asyncio.run(run())


def test_same_control_can_move_to_another_table_index_without_rebinding():
    first = item("AXButton", title="Check", id="original")
    moved = {**first, "n": 2}
    result, sent = perform([first], [moved, item("AXStatus", value=EXPECTED)], lines=["press #1"])
    assert result["verified"] is True
    assert sent == ["press #1"]


def test_missing_initial_table_cannot_be_used_to_claim_an_edit():
    result, sent = perform(None, [item("AXStatus", value=EXPECTED)], lines=["press return"])
    uncertain(result)
    assert result["reason"] == "missing_baseline"
    assert len(sent) == 1


@pytest.mark.parametrize("key,value", [("display", 5), ("region", [1, 2, 3, 4]), ("windows", 2), ("scale", 1.5)])
def test_frame_geometry_or_window_count_changed(key, value):
    def update(s, _):
        frame(s, 2)
        s.ring.newest().meta[key] = value
        table(s, 2, [item("AXStatus", value=EXPECTED)])
        return {"ok": True}

    result, sent = perform([], None, on_command=update)
    uncertain(result)
    assert sent == [SCROLL]


def test_a_disabled_preexisting_message_is_still_old_text():
    result, _ = perform([item("AXStatus", enabled=False, value=EXPECTED)], [item("AXStatus", value=EXPECTED)])
    uncertain(result)
    assert result["reason"] == "preexisting_text"


def test_same_table_position_cannot_substitute_a_different_status_control():
    result, _ = perform([item("AXStatus", id="left", value="Waiting")],
                        [item("AXStatus", id="right", value=EXPECTED)])
    uncertain(result)


def test_first_unbound_caption_after_scroll_needs_more_than_the_expected_word():
    result, _ = perform(None, [item("AXStatus", value=EXPECTED)])
    uncertain(result)


def test_stale_baseline_is_not_an_empty_baseline():
    async def run():
        s = prepared()
        frame(s, 2)

        async def request(key, kind, timeout, **data):
            assert kind == "computer.commands"
            frame(s, 3)
            table(s, 3, [item("AXStatus", value=EXPECTED)])
            return {"ok": True}

        s.request = request
        try:
            result = await s.call("act_intent", lines=[SCROLL], expect_text=EXPECTED, timeout_s=0.1)
            uncertain(result)
            assert result["reason"] == "stale_baseline"
        finally:
            await s.close()

    asyncio.run(run())


def test_new_frame_during_a_long_scan_invalidates_an_early_match():
    def update(s, _):
        frame(s, 2)
        table(s, 2, [item("AXStatus", value=EXPECTED)] + [item("AXButton", n=i) for i in range(2, 14)])
        loop = asyncio.get_running_loop()
        loop.call_soon(frame, s, 3)
        loop.call_soon(table, s, 3, [])
        return {"ok": True}

    result, sent = perform([], None, on_command=update)
    uncertain(result)
    assert sent == [SCROLL]
