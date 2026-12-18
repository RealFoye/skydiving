"""Local evidence for one already-dispatched intent. Never issue or retry commands."""

from __future__ import annotations

import asyncio
import unicodedata

from ..commands import MUTATING, Command
from ..decide.local import readings
from ..safety.gate import SENSITIVE_FIELD, SafetyGate

STATIC = {"axstatictext", "statictext"}
OUTPUT = STATIC | {"axstatus", "status", "statusbar"}


def _text(value: str) -> str:
    return " ".join(unicodedata.normalize("NFKC", value).casefold().split())


def _output(el: dict) -> bool:
    # Allow known output roles only, before even looking up a value. In
    # particular, a search field containing the query is not a search result.
    if el["role"].casefold() not in OUTPUT:
        return False
    if SafetyGate.protected_input(el) or el.get("dialog"):
        return False
    return not any(
        SENSITIVE_FIELD.search(s)
        for key in ("id", "title", "label", "placeholder", "help", "ancestor")
        if el.get(key)
        for s in readings(el[key])
    )


async def _safe_outputs(rows, deadline):
    # The privacy checks can be expensive on a full AX table with long
    # labels. Do them after dispatch and yield to stop/target-change events.
    loop = asyncio.get_running_loop()
    for i, el in enumerate(rows):
        if i and i % 8 == 0:
            await asyncio.sleep(0)
        if loop.time() >= deadline:
            return
        if _output(el):
            yield el


def _identity(el: dict) -> tuple:
    # #N is only an index within a table. Never use a field's value as identity.
    return tuple(el.get(k) for k in ("role", "id", "title", "label", "x", "y", "w", "h"))


def _scope(session, frame) -> tuple:
    return (session.id, session.lane, session.target_app, session.mode, session.capture_mode,
            session.display, frame.width, frame.height, frame.meta.get("display"),
            frame.meta.get("region"), frame.meta.get("windows"), frame.meta.get("scale"),
            session.state.get("frontmost_app") if session.mode == "drive" else None)


def _result_text(el: dict, needle: str, scroll: bool, outputs: set[tuple], has_baseline: bool) -> bool:
    # A title/label (including a duplicated value) normally names a control.
    # A scroll can also reveal a read-only result line carried entirely in
    # AXStaticText.title. Require a separate payload beyond the requested prefix.
    if el.get("enabled") is False:
        return False
    static = el["role"].casefold() in STATIC
    known = _identity(el) in outputs
    if static and not (known or scroll):
        return False
    if not static and not known and any(old[0] == el["role"] for old in outputs):
        return False  # a different status control has replaced the one we knew
    value = _text(el.get("value", ""))
    names = {_text(el.get(key, "")) for key in ("title", "label")}
    if not value and scroll and static:
        value = _text(el.get("title", ""))
    elif not value or value in names or needle in names:
        return False
    elif value == needle:
        return known or (has_baseline and not static)
    # No arbitrary substring matches, e.g. "saved" in "unsaved".
    rest = value.removeprefix(needle)
    return scroll and rest != value and bool(rest) and rest[0] in " :" and any(c.isalnum() for c in rest)


class IntentEvidence:
    """Capture the precondition before a batch, then check only newer observations.

    The receipt is for a local text observation, never proof of external
    delivery. No input values, neighboring results or page text are returned.
    """

    def __init__(self, session, expected: str | None):
        self.changes = session.ring.changes
        self.expected = expected or ""
        self.needle = _text(self.expected)
        self.reason = None
        self.targets = set()
        self.baselines = {}
        self.outputs = set()
        self.checked = set()
        self.posted = False
        frame = session.ring.newest()
        self.scope = _scope(session, frame) if frame else None

    def before_post(self, session, cmd: Command) -> None:
        """Run after approval, immediately before sending each mutating command.

        The last action must have its own newer observation. Do not use an ACK
        timestamp: the client can stream a frame before acknowledging, and
        multiple commands can share one clock tick on Windows.
        """
        if cmd.verb not in MUTATING:
            return
        self.posted = True
        self.last_changes = session.ring.changes
        self.seq = session.ring.seq
        if self.reason or not self.needle or session.mode == "dry-run":
            return
        frame = session.ring.newest()
        if frame is None or _scope(session, frame) != self.scope:
            self.reason = "target_changed"
            return
        if session.local or not session.target_app:
            self.reason = "unbound_target"
            return
        if cmd.verb in {"type", "el_type"}:
            entered = _text(cmd.args["text"])
            if entered and (self.needle in entered or entered in self.needle):
                self.reason = "input_echo"
                return
        self.scroll = cmd.verb == "scroll"
        before = session.elements.latest
        if before is None:
            # A scroll can reveal a result line in the client's first AX
            # table. No baseline for an edit means no proof of a change.
            if not self.scroll:
                self.reason = "missing_baseline"
            return
        if before.truncated or before.frame_seq != frame.seq or not before.fits(frame.width, frame.height):
            self.reason = "stale_baseline"
            return
        if "element" in cmd.args:
            if cmd.args["table"] != before.table:
                self.reason = "target_changed"
                return
            self.targets.add(_identity(cmd.args["element"]))
        # Parsed rows are immutable, even when "unchanged" advances the
        # table's frame sequence. Do not copy or inspect input fields.
        if before.table not in self.baselines:
            self.baselines[before.table] = tuple(
                el for el in before.elements.values() if el["role"].casefold() in OUTPUT
            )

    async def _check_baselines(self, deadline):
        for rows in self.baselines.values():
            self.outputs.clear()
            async for el in _safe_outputs(rows, deadline):
                if el.get("id") and el.get("value"):
                    self.outputs.add(_identity(el))
                if any(self.needle in _text(el.get(k, "")) for k in ("value", "title", "label")):
                    self.reason = "preexisting_text"
                    return

    async def _find_local_text(self, session, deadline) -> str | None:
        frame = session.ring.newest()
        if frame is None or frame.seq <= self.seq:
            return None
        # ax.query has no frame_seq. Mixing it with a table would allow
        # results from another observation or the unbound foreground app.
        table = session.elements.latest
        if table is None or table.frame_seq != frame.seq:
            return None
        if table.table in self.baselines or table.table in self.checked:
            return None
        # A client's unchanged notification can advance the sequence of an
        # existing table. Its contents only need to be checked once.
        self.checked.add(table.table)
        if _scope(session, frame) != self.scope or session.guard_tripped():
            self.reason = "target_changed"
            return None
        if table.truncated or not table.fits(frame.width, frame.height):
            self.reason = "invalid_observation"
            return None
        if self.targets:
            current = [_identity(el) for el in table.elements.values()]
            if any(current.count(target) != 1 for target in self.targets):
                self.reason = "target_changed"
                return None
        matches = [
            el async for el in _safe_outputs(table.elements.values(), deadline)
            if _result_text(el, self.needle, self.scroll, self.outputs, bool(self.baselines))
        ]
        # A fresh observation or a timeout can invalidate an in-progress scan.
        if frame is not session.ring.newest() or table is not session.elements.latest:
            return None
        if _scope(session, frame) != self.scope or session.guard_tripped():
            self.reason = "target_changed"
            return None
        if len(matches) > 1:
            self.reason = "ambiguous_result"
        elif matches:
            # Return only text the caller already supplied, never the rest
            # of a potentially sensitive or instruction-bearing AX value.
            return self.expected
        return None

    async def observe(self, session, *, wait_change: bool, timeout: float) -> dict:
        loop = asyncio.get_running_loop()
        end = loop.time() + timeout
        if not self.posted:
            self.reason = "no_action_receipt"
        if not self.reason:
            await self._check_baselines(end)
        while not self.reason and loop.time() < end:
            if not wait_change or session.ring.changes > self.last_changes:
                if not self.needle:
                    break
                matched = await self._find_local_text(session, end)
                if matched and loop.time() < end:
                    return {"changed": session.ring.changes > self.changes, "verified": True, "matched": matched}
                if self.reason:
                    break
            await asyncio.sleep(min(0.025, max(0.0, end - loop.time())))
        reason = self.reason or ("not_observed" if self.needle else "no_expected_text")
        return {"changed": session.ring.changes > self.changes, "verified": False, "matched": None, "reason": reason}
