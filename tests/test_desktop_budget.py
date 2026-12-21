"""37e remains the ordinary desktop planner's reference on both clients."""
import asyncio

from freefall.config import Config
from freefall.server import window_session
from freefall.server.dispatch import MAX_RECOVERIES


def test_window_worker_uses_the_same_turn_and_time_limits_as_mac(monkeypatch):
    seen = []

    class StubHub:
        def __init__(self, cfg, *, session_factory):
            seen.append(cfg)

        async def websocket(self, pipes):
            assert pipes == "fixture"

    monkeypatch.setattr(window_session, "Hub", StubHub)
    for pictures in (False, True):
        asyncio.run(window_session.run_session(None, pictures, pipes="fixture"))
    assert len(seen) == 2
    for cfg in (Config(), *seen):
        assert cfg.max_turns == cfg.drawing_turns == cfg.workflow_turns == 60
        assert cfg.max_seconds == 900 and cfg.max_tokens == 4096
    assert MAX_RECOVERIES + 1 == 10
    # Explicit user configuration must still win.
    custom = Config(max_turns=29, max_seconds=301)
    assert custom.drawing_turns == custom.workflow_turns == custom.max_turns == 29
    assert custom.max_seconds == 301
