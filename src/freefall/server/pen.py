"""Evidence for pen strokes drawn in an app. No screen capture or input here.

A pen stroke is one `drag` line along a whole polyline, which the client draws
in one go (down, every point, up). Like the open-source desktop agents that
draw in Notes, Freeform and Paint, the brain checks a stroke once before it is
sent (drive mode, the same app in front, the same screen geometry) and looks
for ink afterwards. It never times individual points or compares pixels
between strokes: a slow model or the app's own toolbar changes must not cut a
drawing short.
"""

import re
from io import BytesIO

from PIL import Image, ImageChops

INK_PEAK = 16  # largest channel difference that still counts as JPEG noise


def ink_visible(before, after, paths) -> bool | None:
    """Whether `after` shows a change near the strokes compared with `before`.

    None when it cannot be told (no frames, another size, a broken image)."""
    if before is None or after is None or not paths:
        return None
    if (before.width, before.height) != (after.width, after.height):
        return None
    if before.jpeg == after.jpeg:
        return False
    xs = [x for path in paths for x, _ in path]
    ys = [y for path in paths for _, y in path]
    box = (max(0, min(xs) - 12), max(0, min(ys) - 12),
           min(before.width, max(xs) + 13), min(before.height, max(ys) + 13))
    if box[2] - box[0] < 2 or box[3] - box[1] < 2:
        return None
    try:
        with Image.open(BytesIO(before.jpeg)) as a, Image.open(BytesIO(after.jpeg)) as b:
            if a.size != b.size or a.size != (before.width, before.height):
                return None
            delta = ImageChops.difference(a.crop(box).convert("RGB"), b.crop(box).convert("RGB"))
    except (ValueError, OSError):
        return None
    return any(peak > INK_PEAK for _, peak in delta.getextrema())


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
    """Strokes the client acknowledged in this drawing. No persistence or replay."""

    def __init__(self):
        self.front = None  # the app in front for this drawing's first stroke
        self.strokes = 0
        self.turn_paths = []  # strokes acknowledged this turn
        self.turn_before = None  # the frame the planner saw before this turn's first stroke
        self.last_t = None  # when the last stroke was acknowledged

    def start_turn(self):
        self.turn_paths = []
        self.turn_before = None

    def record(self, path, before, now):
        if not self.turn_paths:
            self.turn_before = before
        if path not in self.turn_paths:
            self.turn_paths.append(path)
            self.strokes += 1
        self.last_t = now
