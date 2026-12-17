"""Per-request checks for acknowledged pen gestures. No screen capture or input here."""

import re
from io import BytesIO

from PIL import Image, ImageChops, ImageDraw


class PenStroke:
    """Validate the next move against the planner's view, allowing only
    already acknowledged ink from adjacent penpaths in this turn."""

    def __init__(self, path, frame, front, now, previous=()):
        self.path, self.frame, self.front, self.start = path, frame, front, now
        self.previous = previous
        self.index = 1
        self.released = False
        self.checked = None

    def matches(self, latest, front, now, *, starting=False, finished=False):
        # Never extend a live drag. An already released batch can instead
        # be checked against a recent frame that shows its actual marks.
        if (latest is None or self.front != front
                or (not finished and now - self.start > 1.5)
                or (finished and (not self.released or not self.front or now - latest.t > 3.0))
                or any(self.frame.meta.get(k) != latest.meta.get(k) for k in ("windows", "region", "scale", "display"))
                or (self.frame.width, self.frame.height) != (latest.width, latest.height)):
            return False
        if not finished and (latest is self.checked or self.frame.jpeg == latest.jpeg):
            return True
        points = self.path
        if finished:
            points = (*points, *(p for line in self.previous for p in line))
        xs, ys = zip(*points)
        box = (max(0, min(xs) - 48), max(0, min(ys) - 48),
               min(self.frame.width, max(xs) + 49), min(self.frame.height, max(ys) + 49))
        try:
            with Image.open(BytesIO(self.frame.jpeg)) as a, Image.open(BytesIO(latest.jpeg)) as b:
                if a.size != b.size or a.size != (self.frame.width, self.frame.height):
                    return False
                delta = ImageChops.difference(a.crop(box).convert("RGB"), b.crop(box).convert("RGB"))
        except (ValueError, OSError):
            return False
        if finished and not any(peak > 16 for _, peak in delta.getextrema()):
            return False  # Input was acknowledged but there is no visible ink.
        # Tolerate JPEG bleed near the actual polyline, never the connecting
        # distance between two strokes or any not-yet-executed segments.
        mask = ImageDraw.Draw(delta)
        paths = self.previous if starting else (*self.previous, self.path[:self.index])
        for segment in paths:
            drawn = [(x - box[0], y - box[1]) for x, y in segment]
            mask.line(drawn, fill=0, width=25)
            for x, y in drawn:
                mask.ellipse((x - 12, y - 12, x + 12, y + 12), fill=0)
        if any(peak > 16 for _, peak in delta.getextrema()):
            return False
        self.checked = latest
        return True

    def accepts(self, command, latest, front, now):
        return (command.pen_path is self.path and self.index < len(self.path)
                and (command.args["x"], command.args["y"]) == self.path[self.index]
                and self.matches(latest, front, now))


# A progress statement may have been emitted with say (normally a question)
# or done. Do not reinterpret questions, requests for help or failure reports.
_PARTIAL = re.compile(
    r"尚未完成|(?:还|仍)?没(?:有)?画完|未画完|还没(?:有)?完成|只画(?:了|出)|画(?:了|出)(?:一)?部分|尚未画好|"
    r"\b(?:not (?:yet )?(?:finished|complete|done)|unfinished|incomplete|partially (?:drawn|complete))\b", re.I
)
_BLOCKED = re.compile(
    r"[?？]|请|你|您|是否|能否|吗|呢|需要|无法|不能|找不到|未找到|看不|失败|遮挡|弹窗|停止|暂停|取消|中断|"
    r"不确定|不安全|权限|切换|离开|等待|错误|阻止|不可用|"
    r"\b(?:please|you|should|could|would|need|cannot|can't|unable|fail\w*|stop\w*|pause\w*|"
    r"unsure|blocked|switch\w*|dialog|permission|wait\w*|interrupt\w*|error)\b", re.I
)


def unfinished_drawing(text):
    return bool(text and _PARTIAL.search(text))


def needs_user(text):
    return bool(_BLOCKED.search(text))


class PenProgress:
    """Short-lived evidence for the current drawing. No persistence or replay."""

    def __init__(self):
        self.paths = set()
        self.last = None
        self.released_at = None
        self.retries = 0
        self.previous_count = 0
        self.pending = False

    def record(self, stroke, now):
        self.paths.add(stroke.path)
        self.last = stroke
        self.released_at = now

    def visible(self, session):
        latest = session.ring.newest()
        return (self.last is not None and latest is not None and latest.t > self.released_at
                and session.mode == "drive" and session.consent and not session.stopping
                and not session.guard_tripped() and not session.state.get("held")
                and self.last.matches(latest, session.state.get("frontmost_app"),
                                      session.clock.now(), finished=True))

    def request(self, session):
        # One retry per batch that actually made progress, at most two in
        # the task. A second identical progress report cannot restart it.
        if self.retries >= 2 or len(self.paths) <= self.previous_count or not self.visible(session):
            return False
        self.retries += 1
        self.previous_count = len(self.paths)
        self.pending = True
        return True

    def allows(self, cmd):
        if not self.retries:
            return True
        if cmd.pen_path:
            return cmd.pen_path not in self.paths and cmd.pen_path[::-1] not in self.paths
        # No re-opening the app, keyboard input, tool changes or other
        # side effects during recovery. Only validated penpaths can act.
        return cmd.verb in {"inspect", "say", "done", "note", "wait"}
