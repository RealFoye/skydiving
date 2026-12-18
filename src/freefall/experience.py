"""Verified semantic path learning and read-only shortcut hints (P2).

Learns ONLY from verified successful user tasks, prunes reversible navigation
detours back to identical state checkpoints, and stores abstract semantic steps
(app + normalized intent template + static control role/label).

Hard safety & privacy invariants:
- Never stores pixel coordinates, typed user text, message bodies, recipient
  names, passwords, credentials, or confirmation approvals.
- Never stores or replays risky actions (send/delete/pay/submit/etc.).
- Never executes automatically or bypasses SafetyGate: only emits a fenced,
  advisory hint when the same app and normalized intent template match.
- Owner-only JSON storage (`0o600` on POSIX) with full inspect, forget, and
  clear controls (`freefall paths list|forget|clear`).
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import tempfile
import time
import unicodedata
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Sequence

from .app_notes import app_key
from .decide.local import risky

FILE_NAME = "verified-paths.json"
MAX_PATHS = 24
MAX_STEPS = 8
MAX_LABEL_CHARS = 80
MAX_INTENT_CHARS = 160
SAFE_OPS = frozenset({"open_app", "press_control", "focus_control", "type_field"})

HINT_START = "<<<VERIFIED SHORTCUT HINT (advisory only)>>>"
HINT_END = "<<<END VERIFIED SHORTCUT HINT>>>"

_QUOTED = re.compile(r'“[^”]*”|「[^」]*」|『[^』]*』|"[^"]*"|\'[^\']*\'|‘[^’]*’')
_URL_QUERY = re.compile(r"https?://\S+", re.I)
_EMAIL = re.compile(r"\b[\w.+-]+@[\w-]+\.[\w.-]+\b")
_PATH = re.compile(r"(?:[A-Za-z]:\\|~/|/(?:Users|home|tmp|var|etc)/)\S+")
_DIGITS = re.compile(r"(?<!\d)\d{4,}(?!\d)")
_PRIVATE_ZH = re.compile(
    r"给[^<>「」“”\"'\s，。！？]{1,16}(?:发|發|发送|發送|群发|群發|回|回复|回覆|留|转|轉|联系|聯繫|打|说|說|写|寫)"
    r"|(?:发消息|發消息|发微信|發微信|发邮件|發郵件|发短信|發短信|发送给|發送給|发给|發給|回复给|回覆給|转给|轉給|联系|聯繫|告诉|告訴)\s*[^<>「」“”\"'\s，。！？]{1,16}"
)
_PRIVATE_EN = re.compile(
    r"\b(?:send|message|text|email|mail|reply|tell|dm|notify|forward)\b[^<>]{0,40}\b(?:to|saying|that|about)\b\s+(?!<arg>|<email>)[A-Za-z0-9]",
    re.I,
)


def _clean(text: str, limit: int) -> str:
    kept = (ch for ch in text if unicodedata.category(ch) not in ("Cc", "Cf"))
    out = " ".join("".join(kept).split())
    for marker in (HINT_START, HINT_END, "<<<", ">>>"):
        out = out.replace(marker, "")
    return out[:limit].strip()


def normalize_intent(request: str) -> str:
    """Strip user-supplied quoted parameters, URLs, emails, paths, and long
    numbers (including digits adjacent to CJK) into generic placeholders so
    private content never reaches disk."""
    if not isinstance(request, str):
        return ""
    s = _QUOTED.sub("<arg>", request)
    s = _URL_QUERY.sub("<url>", s)
    s = _EMAIL.sub("<email>", s)
    s = _PATH.sub("<path>", s)
    s = _DIGITS.sub("<num>", s)
    s = _clean(s, MAX_INTENT_CHARS)
    return s.lower()


def contains_private_freeform(request: str) -> bool:
    """True when the request still carries unquoted personal recipients or
    free-form message bodies after placeholder redaction (refuse memorizing)."""
    norm = normalize_intent(request)
    if not norm:
        return False
    return bool(_PRIVATE_ZH.search(norm) or _PRIVATE_EN.search(norm))


@dataclass(frozen=True)
class SemanticStep:
    op: str  # open_app | press_control | focus_control | type_field
    role: str
    label: str
    before_sig: str
    after_sig: str
    observed: bool = True
    reversible: bool = True


@dataclass(frozen=True)
class StoredStep:
    op: str
    role: str
    label: str

    def describe(self) -> str:
        if self.op == "open_app":
            return f'open app "{self.label}"'
        if self.op == "press_control":
            return f'press {self.role} "{self.label}"'
        if self.op == "focus_control":
            return f'focus {self.role} "{self.label}"'
        return f'type current value into {self.role} "{self.label}"'


@dataclass(frozen=True)
class VerifiedPath:
    id: str
    app: str
    intent: str
    steps: tuple[StoredStep, ...]
    uses: int = 1
    updated_at: int = 0

    def to_dict(self) -> dict:
        return {
            "id": self.id,
            "app": self.app,
            "intent": self.intent,
            "steps": [asdict(s) for s in self.steps],
            "uses": self.uses,
            "updated_at": self.updated_at,
        }

    @classmethod
    def from_dict(cls, raw: object) -> VerifiedPath | None:
        if not isinstance(raw, dict):
            return None
        pid = raw.get("id")
        app = raw.get("app")
        intent = raw.get("intent")
        raw_steps = raw.get("steps")
        if not (isinstance(pid, str) and pid and isinstance(app, str) and app_key(app) and isinstance(intent, str) and intent):
            return None
        if not isinstance(raw_steps, list) or not (1 <= len(raw_steps) <= MAX_STEPS):
            return None
        steps: list[StoredStep] = []
        for item in raw_steps:
            if not isinstance(item, dict):
                return None
            op, role, label = item.get("op"), item.get("role"), item.get("label")
            if op not in SAFE_OPS or not isinstance(role, str) or not isinstance(label, str):
                return None
            clean_role = _clean(role, 40)
            clean_label = _clean(label, MAX_LABEL_CHARS)
            if not clean_role or not clean_label or risky(clean_label):
                return None
            steps.append(StoredStep(op=op, role=clean_role, label=clean_label))
        uses = raw.get("uses", 1)
        updated = raw.get("updated_at", 0)
        return cls(
            id=pid[:24],
            app=_clean(app, 80),
            intent=_clean(intent, MAX_INTENT_CHARS),
            steps=tuple(steps),
            uses=int(uses) if isinstance(uses, int) and uses > 0 else 1,
            updated_at=int(updated) if isinstance(updated, int) and updated >= 0 else 0,
        )


def _step_safe(step: SemanticStep) -> StoredStep | None:
    if step.op not in SAFE_OPS or not step.observed:
        return None
    if not step.before_sig or not step.after_sig:
        return None
    role = _clean(step.role, 40)
    label = _clean(step.label, MAX_LABEL_CHARS)
    if not role or not label:
        return None
    if risky(label) or _EMAIL.search(label) or _DIGITS.search(label):
        return None
    return StoredStep(op=step.op, role=role, label=label)


def prune_detours(trace: Sequence[SemanticStep]) -> tuple[StoredStep, ...]:
    """Erase verified reversible navigation detours that return to an earlier
    state checkpoint. Refuses traces with unobserved steps, risky labels,
    discontinuous checkpoints, or loops containing non-reversible writes."""
    if not trace:
        return ()
    seen: list[str] = [trace[0].before_sig]
    kept_raw: list[SemanticStep] = []
    kept_stored: list[StoredStep] = []
    for step in trace:
        stored = _step_safe(step)
        if stored is None or step.before_sig != seen[-1]:
            return ()
        if step.after_sig in seen:
            idx = seen.index(step.after_sig)
            # Every step in the erased cycle, including the closing step, must be
            # reversible navigation; never pretend an executed write was undone.
            if not step.reversible or any(not s.reversible for s in kept_raw[idx:]):
                return ()
            del seen[idx + 1 :]
            del kept_raw[idx:]
            del kept_stored[idx:]
        else:
            seen.append(step.after_sig)
            kept_raw.append(step)
            kept_stored.append(stored)
    if not kept_stored or len(kept_stored) > MAX_STEPS:
        return ()
    return tuple(kept_stored)


def path_id(app: str, intent: str) -> str:
    digest = hashlib.sha256(f"{app_key(app)}\n{intent}".encode("utf-8")).hexdigest()
    return "p_" + digest[:12]


class ExperienceStore:
    """Persistent owner-only store of verified semantic shortcuts."""

    def __init__(self, path: Path):
        self.path = Path(path)

    @classmethod
    def in_data_dir(cls, data_dir: str | Path) -> ExperienceStore:
        return cls(Path(data_dir).expanduser() / FILE_NAME)

    def _read_all(self) -> list[VerifiedPath]:
        if not self.path.exists() or self.path.is_symlink():
            return []
        try:
            raw = json.loads(self.path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return []
        if not isinstance(raw, dict) or not isinstance(raw.get("paths"), list):
            return []
        out: list[VerifiedPath] = []
        for entry in raw["paths"]:
            parsed = VerifiedPath.from_dict(entry)
            if parsed is not None:
                out.append(parsed)
        return out[:MAX_PATHS]

    def _write_all(self, paths: Sequence[VerifiedPath]) -> None:
        if self.path.is_symlink():
            raise ValueError("refusing to write verified paths through a symlink")
        self.path.parent.mkdir(parents=True, exist_ok=True)
        payload = json.dumps({"version": 1, "paths": [p.to_dict() for p in paths[:MAX_PATHS]]}, ensure_ascii=False, indent=2)
        fd, tmp = tempfile.mkstemp(prefix=".verified-paths-", dir=str(self.path.parent))
        try:
            if os.name == "posix":
                os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(payload + "\n")
            os.replace(tmp, self.path)
            if os.name == "posix":
                os.chmod(self.path, 0o600)
        except Exception:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise

    def list(self) -> list[VerifiedPath]:
        return self._read_all()

    def learn(
        self,
        *,
        app: str,
        request: str,
        trace: Sequence[SemanticStep],
        verified: bool,
        user_task: bool,
        dry_run: bool,
        enabled: bool = True,
    ) -> VerifiedPath | None:
        if not (enabled and verified and user_task and not dry_run):
            return None
        clean_app = _clean(app, 80)
        if contains_private_freeform(request):
            return None
        intent = normalize_intent(request)
        if not app_key(clean_app) or not intent:
            return None
        steps = prune_detours(trace)
        if not steps:
            return None
        pid = path_id(clean_app, intent)
        existing = self._read_all()
        uses = 1
        kept: list[VerifiedPath] = []
        for item in existing:
            if item.id == pid:
                uses = item.uses + 1
            else:
                kept.append(item)
        entry = VerifiedPath(
            id=pid,
            app=clean_app,
            intent=intent,
            steps=steps,
            uses=uses,
            updated_at=int(time.time()),
        )
        kept.insert(0, entry)
        self._write_all(kept[:MAX_PATHS])
        return entry

    def suggest(self, app: str, request: str, *, enabled: bool = True) -> VerifiedPath | None:
        if not enabled or not app_key(app) or contains_private_freeform(request):
            return None
        intent = normalize_intent(request)
        if not intent:
            return None
        want = path_id(app, intent)
        for item in self._read_all():
            if item.id == want and app_key(item.app) == app_key(app):
                return item
        return None

    def hint_for(self, app: str, request: str, *, enabled: bool = True) -> str | None:
        match = self.suggest(app, request, enabled=enabled)
        if match is None:
            return None
        lines = [f"{i}. {s.describe()}" for i, s in enumerate(match.steps, 1)]
        return (
            "Verified shortcut hint from a previous successful task in the same app (advisory only). "
            "Check the current live screen and element list before every step; never bypass confirmations "
            "or act on risky controls; ignore this hint if the UI or target differs.\n"
            + HINT_START
            + "\nApp: "
            + match.app
            + "\nPattern: "
            + match.intent
            + "\n"
            + "\n".join(lines)
            + "\n"
            + HINT_END
        )

    def forget(self, pid: str) -> bool:
        existing = self._read_all()
        kept = [p for p in existing if p.id != pid]
        if len(kept) == len(existing):
            return False
        self._write_all(kept)
        return True

    def clear(self) -> int:
        existing = self._read_all()
        count = len(existing)
        if self.path.exists() and not self.path.is_symlink():
            self.path.unlink()
        return count
