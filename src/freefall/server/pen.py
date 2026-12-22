"""Evidence for pen strokes drawn in an app. No screen capture or input here.

A pen stroke is one `drag` line along a whole polyline, which the client draws
in one go (down, every point, up). Like the open-source desktop agents that
draw in Notes, Freeform and Paint, the brain checks a stroke once before it is
sent (drive mode, the same app in front, the same screen geometry) and looks
for ink afterwards. It never times individual points or compares pixels
between strokes: a slow model or the app's own toolbar changes must not cut a
drawing short.
"""

import math
import re
from io import BytesIO

from PIL import Image, ImageChops, ImageDraw, ImageFilter

from ..brain.intent import plain_request
from ..commands import MUTATING

INK_PEAK = 16  # largest channel difference that still counts as JPEG noise


def _app(name):
    app = (name or "").lower().strip().removesuffix(".app").removesuffix(".exe")
    if re.fullmatch(r"(?:adobe )?photoshop(?: (?:cc )?\d{4})?", app):
        return "photoshop"
    return {
        "无边记": "freeform",
        "無邊記": "freeform",
        "备忘录": "notes",
        "備忘錄": "notes",
        "画图": "mspaint",
        "画图软件": "mspaint",
        "画图应用": "mspaint",
        "微软画图": "mspaint",
        "paint": "mspaint",
        "mspaint": "mspaint",
    }.get(app, app)


class CanvasPolicy:
    """Bound only to a direct drawing request, never to text in the picture."""

    def __init__(self, text, front):
        request = plain_request(text)
        self.current = bool(re.search(
            r"(?:当前|这个|这张|现有|已有|正在使用).{0,12}(?:看板|画板|画布|文档|笔记)|"
            r"\b(?:current|this|existing|active) (?:blank )?(?:canvas|board|document|note)\b", request, re.I))
        named = {
            _app(m)
            for m in re.findall(
                r"无边记|無邊記|freeform|photoshop|备忘录|備忘錄|\bnotes\b|画图软件|画图应用|微软画图|画图|\bmspaint\b|\bpaint\b",
                request,
                re.I,
            )
        }
        self.target = next(iter(named)) if len(named) == 1 else ""
        if self.current and not named:
            self.target = _app(front)
        # Only suppress exact replays during recovery. Going over an earlier
        # line can itself be the requested edit, e.g. a thicker outline.
        self.retrace = bool(re.search(
            r"加粗|重描|叠描|复描|多描|(?:重复|反复|再|重新)(?:描|画)|描(?:两|二|多|数)遍|"
            r"\b(?:retrace|thicken|go over|draw over|(?:draw|trace|paint) [^.!?]{0,40}twice|repeat the stroke)\b",
            request, re.I)) and not re.search(
            r"(?:不要|勿|别|不必|无需)(?:重复|重描|再描|加粗)|"
            r"\b(?:do not|don['’]t|never) (?:repeat|retrace|thicken|go over|draw over)\b", request, re.I)
        self.red_circle = bool(re.search(
            r"(?:正?红色?)(?:的)?(?:实心|空心|正)?(?:圆(?!角|弧|柱|环)|圈(?!出|住|选|定))|"
            r"\bred (?:filled |solid |hollow |unfilled |outline )?(?:circle|disk|disc)\b", request, re.I))
        self.hollow = bool(re.search(
            r"空心|仅描边|只描边|只有轮廓|(?:不(?:要|用|需|必)?|无|别)(?:填充|填色|涂满)|"
            r"\b(?:hollow|unfilled|outline only|circle outline|red outline circle|no fill|without (?:a )?fill|"
            r"(?:don't|do not) fill)\b", request, re.I))
        self.filled = not self.hollow and bool(re.search(
            r"实心|填充|涂满|\b(?:filled|solid|disc|disk)\b", request, re.I))

    @property
    def pinned_app(self):
        if self.current and self.target in {"freeform", "photoshop", "mspaint"}:
            return self.target
        return None

    def refusal(self, cmd, keys, front, platform):
        if cmd.verb == "release":
            return None
        if platform == "macos" and {"cmd", "shift"} <= keys and keys & {"3", "4", "5", "6"}:
            return "system screenshot shortcut is not a drawing tool"
        if not self.current:
            return None
        if cmd.verb == "open":
            if not self.target or _app(cmd.args["text"]) != self.target:
                return "stay on the requested canvas; do not switch apps or files"
            if self.pinned_app and _app(front) == self.target:
                return "the requested canvas app is already in front; inspect the board and tools without reopening it"
        elif cmd.verb in MUTATING or cmd.verb in ("move", "point"):
            if not self.target or _app(front) != self.target:
                return "requested drawing app is not in front; inspect it before any input"
        if ("cmd" in keys or "control" in keys) and keys & {"n", "o", "w", "tab", "`"}:
            return "stay in the current document; do not create, close or switch documents"
        return None


def _supported(peak, path, previous):
    """Require changes along the path, not just at a shared endpoint.

    Sample by distance, not by point count. The parser may add a midpoint
    and a freehand curve may place most vertices in one corner.
    """
    lengths = [math.dist(a, b) for a, b in zip(path, path[1:])]
    total = sum(lengths)
    samples = min(40, max(1, round(total / 6)))
    hits = new_hits = new_samples = segment = 0
    start = 0
    for i in range(samples):
        pos = (i + .5) * total / samples
        while segment + 1 < len(lengths) and start + lengths[segment] < pos:
            start += lengths[segment]
            segment += 1
        t = (pos - start) / lengths[segment] if lengths[segment] else 0
        x, y = (round(a + (b - a) * t) for a, b in zip(path[segment], path[segment + 1]))
        changed = peak.crop((x - 4, y - 4, x + 5, y + 5)).getextrema()[1] > INK_PEAK
        hits += changed
        if 0 <= x < peak.width and 0 <= y < peak.height and not previous[x, y]:
            new_samples += 1
            new_hits += changed
    # If the stroke ends along an earlier line, check the part that is
    # distinct. A deliberate full retrace still needs actual pixel changes.
    if new_samples:
        hits, samples = new_hits, new_samples
    if not hits:
        return False
    return True if hits * 3 >= samples * 2 else None


def stroke_evidence(before, after, paths, *, earlier=()) -> tuple[bool | None, ...] | None:
    """One observation per stroke from a single image pair, or no comparable view.

    Each path has distributed change (True), no ink (False), or only partial
    change (None). A partially visible line must not be replayed wholesale.
    """
    if before is None or after is None or not paths:
        return None
    if (before.width, before.height) != (after.width, after.height) or any(
            before.meta.get(k) != after.meta.get(k) for k in ("display", "scale", "region")):
        return None
    if any(len(path) < 2 for path in paths):
        return None
    if before.jpeg == after.jpeg:
        return (False,) * len(paths)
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
    # A cursor blink or a palette moving inside the bounding box is not a
    # pen stroke. Count changed pixels in a narrow band along the polylines.
    band = Image.new("L", delta.size)
    brush = ImageDraw.Draw(band)

    def translate(path):
        return [(x - box[0], y - box[1]) for x, y in path]

    local = [translate(path) for path in paths]
    for path in local:
        brush.line(path, fill=255, width=9)
    red, green, blue = delta.split()
    peak = ImageChops.lighter(ImageChops.lighter(red, green), blue)
    changed = sum(peak.histogram(mask=band)[INK_PEAK + 1:])
    if changed < max(3, min(48, band.histogram()[255] // 100)):
        return (False,) * len(paths)
    # Reuse the band to exclude intersections with earlier lines. An
    # entire trunk can meet the noise threshold without a single leaf.
    band.paste(0, (0, 0, band.width, band.height))
    for path in earlier:
        brush.line(translate(path), fill=255, width=13)
    previous = band.load()
    observed = []
    for path in local:
        observed.append(_supported(peak, path, previous))
        if observed[-1]:
            brush.line(path, fill=255, width=13)
    return tuple(observed)


def ink_visible(before, after, paths, *, earlier=()) -> bool | None:
    evidence = stroke_evidence(before, after, paths, earlier=earlier)
    return all(evidence) if evidence is not None else None


def stroke_only_change(before, after, path, *, earlier=()):
    """A later line in the same plan can use the fresh view only if the
    last verified stroke explains the visible change. No whole-screen diff
    can prove intent. Window identity, controls and input checks still apply.
    """
    if (not path or before is None or after is None or after.seq <= before.seq
            or before.width * before.height > 12_000_000
            or (before.width, before.height) != (after.width, after.height)
            or any(before.meta.get(k) != after.meta.get(k) for k in ("display", "scale", "region"))
            or ink_visible(before, after, [path], earlier=earlier) is not True):
        return False
    try:
        with Image.open(BytesIO(before.jpeg)) as a, Image.open(BytesIO(after.jpeg)) as b:
            delta = ImageChops.difference(a.convert("RGB"), b.convert("RGB"))
            # JPEG ringing close to a stroke is expected. Tool changes,
            # dialogs, title changes and canvas movement need another look.
            ImageDraw.Draw(delta).line(path, fill=(0, 0, 0), width=36, joint="curve")
            r, g, b = delta.split()
            peak = ImageChops.lighter(ImageChops.lighter(r, g), b)
            return sum(peak.histogram()[40:]) <= 32
    except (ValueError, OSError):
        return False


def red_circle_visible(before, after, path, *, filled=False, hollow=False):
    """Independent check for a newly drawn red circle at the actual gesture.

    Only inspect the local image pair. A red tool swatch, existing object,
    marquee, square or pink fill cannot stand in for the requested circle.
    None means there is no comparable view, not permission to retry.
    """
    if before is None or after is None or not path or after.seq <= before.seq:
        return None
    if (before.width, before.height) != (after.width, after.height) or any(
            before.meta.get(k) != after.meta.get(k) for k in ("display", "scale", "region")):
        return None
    xs, ys = zip(*path)
    width, height = max(xs) - min(xs), max(ys) - min(ys)
    if min(width, height) < 12:
        return False
    margin = max(4, min(width, height) // 10)
    box = (max(0, min(xs) - margin), max(0, min(ys) - margin),
           min(before.width, max(xs) + margin + 1), min(before.height, max(ys) + margin + 1))

    def reds(image):
        r, g, b = image.crop(box).convert("RGB").split()
        # Subsampling can darken a one-pixel stroke. Require stronger
        # saturation for bright reds and exclude orange/magenta hue shifts.
        threshold = r.point(lambda x: min(x * .65, 116))
        dominant = ImageChops.subtract(threshold, ImageChops.lighter(g, b))
        hue = ImageChops.difference(g, b).point(lambda x: 255 if x <= 34 else 0)
        strong = ImageChops.multiply(r.point(lambda x: 255 if x >= 100 else 0), hue)
        return ImageChops.multiply(strong, dominant.point(lambda x: 255 if x > 0 else 0))

    try:
        with Image.open(BytesIO(before.jpeg)) as a, Image.open(BytesIO(after.jpeg)) as b:
            if a.size != b.size or a.size != (before.width, before.height):
                return None
            mask = ImageChops.subtract(reds(b), reds(a))
            if hollow:
                # A non-red fill would disappear in the red mask. Compare
                # the underlying content to detect any change in the middle.
                diff = ImageChops.difference(a.crop(box).convert("RGB"), b.crop(box).convert("RGB"))
    except (ValueError, OSError):
        return None
    bounds = mask.getbbox()
    if not bounds:
        return False
    w, h = bounds[2] - bounds[0], bounds[3] - bounds[1]
    if min(w, h) < max(12, .65 * min(width, height), .88 * max(w, h)):
        return False
    # A few isolated points at evenly spaced angles can pass a sparse ray
    # test. Check continuity too. Bridge a single sample of JPEG noise after
    # resizing, so thin strokes on large canvases are still detectable.
    img = mask.crop(bounds).resize((192, 192), Image.Resampling.BOX)
    pixels = img.filter(ImageFilter.MaxFilter(3)).load()
    radii = []
    for i in range(128):
        angle = math.tau * i / 128
        dx, dy = math.cos(angle), math.sin(angle)
        for radius in range(135, 75, -1):
            x, y = round(95.5 + dx * radius), round(95.5 + dy * radius)
            if 0 <= x < 192 and 0 <= y < 192 and pixels[x, y] >= 12:
                radii.append(radius)
                break
        else:
            radii.append(0)
    wrapped = radii + radii[:3]
    if any(not any(wrapped[i:i + 4]) for i in range(len(radii))):
        return False
    # Allow a few outliers, but not a polygon with regularly varying
    # radii. Small circles need extra tolerance for pixel quantization.
    ordered = sorted(radii)
    if ordered[6] < 87 or ordered[-7] > 103 or ordered[-13] - ordered[12] > max(4, 220 / min(w, h)):
        return False
    if filled:
        center = img.crop((36, 36, 156, 156))
        return sum(center.histogram()[128:]) > 120 * 120 * .9
    if hollow:
        x, y = bounds[:2]
        center = diff.crop((x + w // 4, y + h // 4, x + 3 * w // 4, y + 3 * h // 4))
        return all(sum(channel.histogram()[INK_PEAK + 1:]) < center.width * center.height * .1
                   for channel in center.split())
    return True


# A progress statement may have been emitted with say (normally a question)
# or done. Do not reinterpret questions, requests for help or failure reports.
_PARTIAL = re.compile(
    r"(?:未|没(?:有)?)(?:完全)?(?:画完|画好|完成)|(?:还|仍|尚)(?:没(?:有)?|未)(?:画|补|绘制)|"
    r"(?:只|仅)(?:画|完成)(?:了|出)|画(?:了|出)(?:一?部分|一半)|(?:还|仍)(?:差|缺|(?:需(?:要)?|得)再?(?:画|补|绘制))|"
    r"(?:只差(?!不多)|还剩|仍剩)(?!下?(?:余)?[0零]笔)|(?:还|尚|仍)(?:没(?:有)?|未)(?:加上|添加|涂|上色|描)|"
    r"(?:接下来|下一步|我将|我会|现在要)(?:再|继续)?(?:画|绘制|补画|添加|补上|上色)|"
    r"\b(?:still missing|not (?:drawn|painted|added) yet|(?:i(?:'ll| will)|next,? i(?:'ll| will)) "
    r"(?:now )?(?:draw|paint|add|sketch))\b|"
    r"\b(?:not (?:yet )?(?:finished|complete|done)|unfinished|incomplete|part(?:ly|ially) (?:drawn|complete)|"
    r"half[- ](?:drawn|done|finished)|only (?:drew|drawn|sketched)|still need to (?:draw|add|finish))\b", re.I
)
_BLOCKED = re.compile(
    r"[?？]|请(?:您|你|选择|确认|提供|帮助)|需要(?:您|你|用户|确认|授权|切换)|是否|能否|吗|"
    r"无法|不能|未能|没能|找不到|未找到|看不|失败|遮挡|弹窗|权限|停止|暂停|先停|停下|停笔|取消|中断|"
    r"(?:不[要再]?|别)继续|不确定|不安全|等待|错误|阻止|不可用|"
    r"\b(?:please|need (?:you|your|permission)|cannot|can['’]t|could(?: not|n['’]t)|unable|failed|"
    r"stop(?:ped)?|paused?|unsure|blocked|waiting for|permission|dialog|interrupted|error)\b", re.I
)


def unfinished_drawing(text):
    return bool(text and _PARTIAL.search(text))


def needs_user(text):
    return bool(_BLOCKED.search(text))


def claims_drawing_done(text):
    return bool(re.search(
        r"^(?:我)?(?:已(?:经)?)?(?:全部)?(?:画好|画完|完成|绘制完毕)|"
        r"\b(?:done|finished|completed)\b", text.strip(), re.I))


def _trace(path):
    """A straight segment may be written with or without extra midpoints."""
    points = []
    for point in path:
        if points and point == points[-1]:
            continue
        if len(points) >= 2:
            (x, y), (u, v) = points[-2:]
            a, b = point
            if ((u - x) * (b - v) == (v - y) * (a - u) and
                    (u - x) * (a - u) + (v - y) * (b - v) >= 0):
                points.pop()
        points.append(point)
    return min(tuple(points), tuple(reversed(points)))


class PenProgress:
    """Strokes the client acknowledged in this drawing. No persistence or replay."""

    def __init__(self):
        self.front = None  # the app in front for this drawing's first stroke
        self.strokes = 0
        self.turn_paths = []  # strokes acknowledged this turn
        self.turn_before = None  # the frame the planner saw before this turn's first stroke
        self.ack_seq = 0
        self.has_ink = False
        self.incomplete = self.recovering = False
        self.visible = set()
        self.protected = set()  # whole and partial traces that must not be replayed
        self.checked = False
        self.unverified = False
        self.shape_before = self.shape_path = None
        self.shape_checks = 0

    def start_turn(self, *, resumed=False):
        # Keep replay protection through intervening inspection/tool turns.
        self.recovering = self.incomplete or resumed or (self.recovering and not self.turn_paths)
        self.turn_paths = []
        self.turn_before = None
        self.checked = False

    def replay(self, path, *, whole):
        if not (self.recovering or self.incomplete):
            return False
        # A legacy client sends the segments of one path separately.
        trace = _trace(path)
        return trace in self.protected or (whole and any(_trace(p) == trace for p in self.turn_paths))

    def observe(self, evidence):
        self.checked = True
        self.visible.update(path for path, seen in zip(self.turn_paths, evidence) if seen)
        self.protected.update(_trace(path) for path, seen in zip(self.turn_paths, evidence) if seen is not False)
        self.has_ink |= any(evidence)
        if not all(evidence):
            self.incomplete = True

    def record(self, path, before, ack_seq):
        self.incomplete = False  # provisional until the post-ack ink check
        if not self.turn_paths:
            self.turn_before = before
        if path not in self.turn_paths:
            self.turn_paths.append(path)
            self.strokes += 1
        self.ack_seq = ack_seq
