"""One short-lived correction to a private, pre-dispatch user task.

A revision is a correlation id, never authority to act. Normal stop is
unconditional. No transfer between connections, no resumed approval, and no
second attempt after a command or review may have left this process.
"""
from __future__ import annotations

import json
import re
import time
from dataclasses import dataclass

from ..brain.intent import RequestScope, StepIntent
from ..safety.delivery import Delivery

_UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")


def eligible(s):
    return ("task.steer" in s.capabilities and not s.lane and s.private_capture
            and s.mode == "background" and s.confirmations and not s.consent
            and s.live is None and not s.acting and not s.guard_tripped()
            and not s.held and not s.state.get("held"))


@dataclass(frozen=True)
class Revision:
    id: str
    task: int
    seq: int
    target: str
    expires: float

    @classmethod
    def offer(cls, s, data):
        rid = data.get("revision_id")
        if (not eligible(s) or not s.current or s.steerable != s.current or s.pending
                or not s.job or s.job.done() or s.stopping or not s.ring.seq
                or s.current not in s.user_tasks or not isinstance(rid, str)
                or not _UUID.fullmatch(rid) or rid in s.used_revisions or len(s.used_revisions) >= 128
                or data != {"scope": "escape", "cmd_ids": [], "released": [],
                            "revision_id": rid, "revision_task": str(s.current)}):
            return None
        active = s.tasks.active()
        if (not active or active.id != s.current or not 0 < len(active.title) <= 1800
                or Delivery.for_request(active.title).requested):
            return None
        s.used_revisions.add(rid)
        return cls(rid, active.id, s.ring.seq, s.target_app, time.monotonic() + 90)

    def original(self, s, data):
        active = s.tasks.get(self.task)
        text = data.get("text")
        latest = s.ring.newest()
        if (not eligible(s) or time.monotonic() >= self.expires or s.target_app != self.target
                or self.task not in s.stopped or not active or active.status != "done"
                or s.current is not None or s.turn_busy() or s.pending or s.ring.seq <= self.seq
                or latest is None or s.fresh_after is None or latest.t < s.fresh_after or latest.seq != s.ring.seq
                or not s.elements.latest or s.elements.latest.frame_seq != s.ring.seq
                or set(data) != {"text", "revision_id"} or data["revision_id"] != self.id
                or not isinstance(text, str) or not text.strip() or len(text) > 1800
                or any(not c.isprintable() and c not in "\n\t" for c in text)
                or Delivery.for_request(text).requested):
            raise ValueError("invalid correction, start a complete new request")
        return active.title


def configure(brain, original, correction):
    # Keep restrictive scope even if a correction is just a replacement date.
    prior, delta = (RequestScope.from_text(t) for t in (original, correction))
    scope = RequestScope(prior.site or delta.site, prior.within or delta.within,
                         prior.read_only or delta.read_only, prior.single_output or delta.single_output)
    intent = StepIntent.for_step(correction, scope)
    intent.search = scope.within
    if not scope.read_only and not intent.expected:
        intent.expected = StepIntent.for_step(original).expected
    brain.revision_intent = intent
    brain.gate.revised = True
    brain.cfg.early_done_threshold = None
    brain.pointer = None
    hint = (
        "The user interrupted BEFORE any action. Apply the correction as the latest instruction. "
        "Use the original only as context, preserving its restrictions. No prior permission survives. "
        "Recheck the current window. Only a read or one reviewed single-line type #N into a named "
        "field is possible. No send, submit, shortcuts, overwrite or click. If uncertain ask and stop. "
        + json.dumps({"original": original, "user_correction": correction}, ensure_ascii=False)
    )
    brain.hints.append(hint)
    brain.private_hints.append(hint)
