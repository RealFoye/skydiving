"""The valid line has arrived. A silent network tail is not a new action."""
import asyncio

import pytest

from freefall.providers.chatgpt import ChatGPTProvider
from freefall.providers.fake import FakeProvider
from test_action_receipts import exercise, final
from test_brain import make


class SilentAfter(FakeProvider):
    def __init__(self, *fragments, fail=False):
        super().__init__()
        self.fragments = fragments
        self.silent = asyncio.Event()
        self.released = asyncio.Event()
        self.closed = asyncio.Event()
        self.calls_made = 0
        self.fail = fail

    async def stream(self, *_args, **_kwargs):
        self.calls_made += 1
        if self.calls_made > 1:
            yield 'done "fresh observation"\n'
            return
        try:
            for fragment in self.fragments:
                yield fragment
            self.silent.set()
            await self.released.wait()
            if self.fail:
                raise ValueError("provider did not accept that turn")
            yield 'click 22 33\ndone "trailing plan"\n'
        finally:
            self.closed.set()


async def finishes_without_eof(task, provider):
    try:
        done, _ = await asyncio.wait({task}, timeout=1.5)
        assert done, "waiting for another token from a stalled provider"
        return await task
    finally:
        provider.released.set()
        if not task.done():
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)


@pytest.mark.parametrize("parts", [
    ('click 4 5\ndone "ok"\n',),
    ('click 4 5\ndo', 'ne "ok"', '\r\nclick 2 3\n'),
])
def test_completed_line_does_not_wait_for_silent_stream_tail(parts):
    async def run():
        brain, _, backend, _ = make("")
        provider = brain.provider = SilentAfter(*parts)
        task = asyncio.create_task(brain.run("test"))
        result = await finishes_without_eof(task, provider)
        assert provider.closed.is_set() and provider.calls_made == 1
        assert result.status == "done" and result.summary == "ok"
        assert [t.command for t in result.timings] == ["click 4 5", 'done "ok"']
        assert [e.kind for e in backend.posted].count("mouse_down") == 1

    asyncio.run(run())


def test_question_is_shown_while_the_sender_is_still_silent(monkeypatch):
    async def run():
        provider = SilentAfter('say "计划去哪个城市？"\n')
        task = asyncio.create_task(exercise(
            monkeypatch, "解释这份计划", [provider], full=True, question=True))
        lines, approvals, events = await finishes_without_eof(task, provider)
        assert provider.closed.is_set() and provider.calls_made == 2
        assert sum(e["type"] == "task.question" for e in events) == 1
        assert final(events)["state"] == "done"
        assert not approvals and not any(line.startswith("click") for line in lines)

    asyncio.run(run())


@pytest.mark.parametrize("intervention", ["stop", "replan", "user"])
def test_stop_or_interrupt_needs_no_model_token_and_never_flushes_an_incomplete_line(intervention):
    async def run():
        brain, _, backend, _ = make("")
        provider = brain.provider = SilentAfter("click 10 15")
        task = asyncio.create_task(brain.run("test"))
        await asyncio.wait_for(provider.silent.wait(), timeout=3)
        if intervention == "stop":
            brain.killswitch.trigger("user stop")
        else:
            brain.interrupt("needs_replan" if intervention == "replan" else "user input")
        result = await finishes_without_eof(task, provider)
        assert provider.closed.is_set() and not backend.posted
        if intervention == "stop":
            assert result.status == "stopped" and result.summary == "user stop"
            assert provider.calls_made == 1
        else:
            assert result.status == "done" and result.summary == "fresh observation"
            assert provider.calls_made == 2

    asyncio.run(run())


def test_a_fragment_is_not_a_complete_terminal_line():
    async def run():
        brain, _, _, _ = make("")
        provider = brain.provider = SilentAfter('done "ok"')
        task = asyncio.create_task(brain.run("test"))
        await asyncio.wait_for(provider.silent.wait(), timeout=3)
        done, _ = await asyncio.wait({task}, timeout=.25)
        assert not done and not provider.closed.is_set()
        provider.released.set()
        await asyncio.wait_for(task, 3)

    asyncio.run(run())


def test_provider_that_requires_an_end_record_still_checks_it():
    async def run():
        brain, _, _, _ = make("")
        provider = brain.provider = SilentAfter('done "untrusted"\n', fail=True)
        provider.requires_stream_completion = True
        task = asyncio.create_task(brain.run("test"))
        await asyncio.wait_for(provider.silent.wait(), timeout=3)
        done, _ = await asyncio.wait({task}, timeout=.25)
        assert not done
        provider.released.set()
        result = await asyncio.wait_for(task, 3)
        assert result.status == "error" and "did not accept" in result.error
        assert provider.closed.is_set()

    asyncio.run(run())
    assert ChatGPTProvider.requires_stream_completion is True


def test_cancellation_of_parent_during_complete_line_closes_the_stream_and_releases_keys():
    async def run():
        brain, _, backend, _ = make("")
        provider = brain.provider = SilentAfter('hold shift\n')
        task = asyncio.create_task(brain.run("test"))
        await asyncio.wait_for(provider.silent.wait(), timeout=3)
        async with asyncio.timeout(3):
            while not brain.executor.held.keys:
                await asyncio.sleep(.001)
        task.cancel()
        with pytest.raises(asyncio.CancelledError):
            await task
        assert provider.closed.is_set()
        assert not brain.executor.held.keys
        assert [e.kind for e in backend.posted] == ["key_down", "key_up"]

    asyncio.run(run())
