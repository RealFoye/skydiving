"""Window assignments come from the native picker, never from a planner.

Each lane owns one connection, one window and one independent task. Only the
three presentation fields are echoed. The group and window never go to a model.
All reservations are synchronous on the hub's event loop. Do not queue stale
desktop commands behind another task.
"""

from __future__ import annotations

import re
from dataclasses import dataclass

COLORS = {"1": "#245AD3", "2": "#047568", "3": "#8544B8"}
TAGGED = {"session.created", "computer.commands", "confirm.request", "ink.draw", "task.updated"}
ALLOWED = {"el_type", "el_press", "el_point", "wait", "say", "note", "done"}
_GROUP = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}")
_WINDOW = re.compile(r"[A-Za-z0-9.:_-]{1,128}")


@dataclass(frozen=True)
class Lane:
    id: str
    label: str
    group: str
    platform: str
    window: str

    @property
    def key(self):
        return self.platform, self.window

    @property
    def tags(self):
        return dict(lane_id=self.id, lane_label=self.label, lane_color=COLORS[self.id])

    @classmethod
    def parse(cls, data):
        fields = {key for key in data if key.startswith("lane_")}
        if not fields:
            return None
        if fields != {"lane_id", "lane_label", "lane_color", "lane_group", "lane_window"}:
            raise ValueError("incomplete lane")
        slot, label = data["lane_id"], data["lane_label"]
        group, window, platform = data["lane_group"], data["lane_window"], data.get("platform")
        if (not all(isinstance(x, str) for x in (slot, label, group, window, platform))
                or slot not in COLORS or data["lane_color"] != COLORS[slot]
                or not label.strip() or len(label) > 80 or not label.isprintable()
                or label != data.get("target_app") or not _GROUP.fullmatch(group)
                or not _WINDOW.fullmatch(window)):
            raise ValueError("invalid lane identity")
        if (platform not in ("macos", "windows")
                or data.get("input_backend") != {"macos": "ax", "windows": "uia"}[platform]
                or data.get("mode") != "background" or data.get("modes") != ["background"]
                or data.get("capture") != "app" or data.get("displays", []) != []
                or data.get("app_notes", False) is not False or data.get("drive_consent", False) is not False
                or data.get("confirmations", True) is not True or data.get("capabilities") != ["ax.elements"]
                or data.get("full_authority", False) is not False):
            raise ValueError("lane requires one private background window")
        return cls(slot, label, group, platform, window)


class LaneCoordinator:
    """A hub may have one native group of up to three private lanes.

    Older clients may still observe. A conventional input session takes the
    entire desktop through its last acknowledgement and any held keys. The
    Windows GUI also arbitrates above its isolated per-window pipe workers.
    """

    def __init__(self):
        self._reserved = {}
        self._owner = None

    def _busy(self):
        s = self._owner
        if s is not None and not (s.pending or s.held or s.state.get("held") or s.turn_busy()):
            self._owner = None
        return self._owner is not None

    def reserve(self, session, lane):
        if self._busy() or any(
            peer.group != lane.group or peer.id == lane.id or peer.key == lane.key
            or peer.platform != lane.platform for peer in self._reserved.values()
        ):
            raise ValueError("window, group or foreground in use")
        self._reserved[session] = lane

    def claim(self, session):
        if session.lane is not None:
            return self._reserved.get(session) == session.lane and session.mode == "background"
        if session.mode in ("dry-run", "guide"):
            return True
        if self._reserved or (self._busy() and self._owner is not session):
            return False
        self._owner = session
        return True

    def release(self, session):
        self._reserved.pop(session, None)
        if self._owner is session:
            self._owner = None
