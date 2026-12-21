"""Line-command grammar, incremental parser and validation.

One command per line. Native drawing clients can group adjacent strokes
before execution. Other commands normally stream as each newline arrives.

    move X Y            click X Y [left|right|middle] [xN]     double X Y
    drag X1 Y1 X2 Y2 [X3 Y3 ...]  (more points: one gesture along the polyline)
    scroll X Y DX DY    type "text"
    press KEY[+KEY]     hold KEY | release KEY                  wait MS
    hold mouse [left|right|middle] | release mouse
    inspect X Y W H     say "short spoken reply"                done "summary"
    task add "..." | task activate ID | task done ID | note "..."
    point "Click the Apply button"   (hand one mouse step to the pointer lane)
    open "Safari" | open "Downloads"  (open or bring forward an app, or open a
                                       folder; the client resolves the name)
    copy X Y W H        (copy that part of the screenshot to the clipboard as
                         an image; the brain crops the frame, the client only
                         puts the picture on the clipboard)
    press #N | click #N  type #N "text"  focus #N   (act on element N of the
                                                     accessibility table)
    point X Y ["label"] | point #N ["label"]        (Guide: show, never act)
    circle X Y R    arrow X1 Y1 X2 Y2    highlight X Y W H    clear
    box, ellipse, line, stroke, step, label, card, text, pen, marker, erase,
    answer                                          (drawings and the answer
                                                     card on the overlay, see
                                                     draw.py; an `ink ` prefix
                                                     is accepted)

Coordinates are screenshot pixels. Element lines are valid only when the
parser has the element table the model was shown (`elements=`); the id must
be in it. They carry no coordinates: the client acts on the element itself. The parser is lenient with what models
actually write: bullets, numbering, backticks, code fences, commas between
numbers, `click(10, 20)` and smart quotes are accepted. Prose lines that do
not start with a verb are ignored (kept in `LineParser.prose`).
"""

from __future__ import annotations

import math
import re
from dataclasses import dataclass, field
from typing import Any, Union

from . import draw, pen_geometry, pen_script
from .act.keys import MODIFIERS, normalize_key, parse_combo

# Every drawing verb (draw.py); the `ink ` prefix takes any of them.
INK_VERBS = draw.DRAW_VERBS
VERBS = {
    "move",
    "click",
    "double",
    "drag",
    "scroll",
    "type",
    "press",
    "hold",
    "release",
    "wait",
    "inspect",
    "say",
    "done",
    "task",
    "note",
    "point",
    "focus",
    "open",
    "tile",
    "ink",
    "copy",
} | INK_VERBS
VERB_ALIASES = {
    "doubleclick": "double",
    "double_click": "double",
    "dblclick": "double",
    "rightclick": "click",
    "right_click": "click",
    "mouse_move": "move",
    "hover": "move",
    "key": "press",
    "hotkey": "press",
    "keypress": "press",
    "sleep": "wait",
    "finish": "done",
    "write": "type",
} | draw.DRAW_ALIASES
# Commands that change the outside world (used by safety and timing).
# Element commands (internal verbs; the wire line is `press #N`, `type #N "..."`,
# `focus #N`). They act on an accessibility element by its id in the table.
ELEMENT_VERBS = {"el_press", "el_type", "el_focus"}
MUTATING = {"click", "double", "drag", "type", "press", "hold", "scroll", "open", "tile", "copy"} | ELEMENT_VERBS
TILE_POSITIONS = {"left", "right", "top", "bottom", "max", "center"}
TILE_ALIASES = {"maximize": "max", "full": "max", "fullscreen": "max"}
# A drag line may carry a whole pen stroke; a turn may draw a whole figure.
MAX_DRAG_POINTS = 200
MAX_PEN_PATHS = 40
POINTER = {"move", "click", "double", "drag", "scroll", "inspect"}
# Rectangles of the screenshot: X Y W H.
RECT_VERBS = {"inspect", "highlight", "copy"}
# Guide mode shows, it never acts: `point X Y` (point_at), `point #N`
# (el_point), drawings and the answer card only draw on the client's overlay.
SHOW_VERBS = {"point_at", "el_point"} | draw.ALL_DRAW_VERBS
# Element-id lines the client resolves in its table (acting or not).
ELEMENT_REF_VERBS = ELEMENT_VERBS | {"el_point"} | draw.ELEMENT_DRAW_VERBS
# Lines with screenshot coordinates (grid conversion, stale checks).
COORD_VERBS = POINTER | {"point_at", "circle", "arrow", "highlight", "copy"}
# Everything Guide mode lets through. Anything else (including `open`) is
# refused in code (brain and client), so a verb added later is refused until
# it is listed here.
GUIDE_VERBS = {"say", "done", "note", "task", "wait", "inspect"} | SHOW_VERBS
STRING_VERBS = {"type", "say", "done", "note", "point", "open"}
MAX_WAIT_MS = 10_000
MIN_COPY_PX = 8  # copy X Y W H: smaller than this is a slip, not a picture
MAX_TYPE_CHARS = 2_000
MAX_POINT_CHARS = 200
MAX_OPEN_CHARS = 200
MAX_LABEL_CHARS = 120
MAX_ELEMENT_ID = 100_000
_ELEMENT = re.compile(r"#(\d{1,6})\b(.*)$", re.S)


def quote(text: str) -> str:
    """Double-quoted, with the escapes `_unquote` (and the Swift parser) read."""
    s = text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t")
    return f'"{s}"'


NAME_KEYS = ("title", "label", "placeholder", "help", "id")


def element_name(el: dict) -> str:
    """The element's visible name: title, label, placeholder, help (tooltip),
    then id."""
    for k in NAME_KEYS:
        v = el.get(k)
        if isinstance(v, str) and v.strip():
            return v.strip()
    return ""


def element_role(el: dict) -> str:
    """AXButton -> button, AXTextField -> textfield."""
    r = str(el.get("role") or "")
    return (r[2:] if r.startswith("AX") else r).lower() or "element"


def element_describe(el: dict) -> str:
    """`button "Send"`; an unnamed element by its nearest named ancestor
    (`button in "Message actions"`). Untrusted app text, name capped at 80."""
    name = element_name(el)
    if name:
        return f"{element_role(el)} {quote(name[:80])}"
    ancestor = el.get("ancestor")
    if isinstance(ancestor, str) and ancestor.strip():
        return f"{element_role(el)} in {quote(ancestor.strip()[:80])}"
    return element_role(el)


def element_names(el: dict) -> list[str]:
    """Every name the element goes by, for the safety gate's name floor: all
    of title, label, placeholder, help and id (an icon button titled "🗑"
    may have id "delete-button"), and the nearest named ancestor when the
    element has no name of its own."""
    out = [v.strip() for k in NAME_KEYS if isinstance(v := el.get(k), str) and v.strip()]
    if not out and isinstance(a := el.get("ancestor"), str) and a.strip():
        out.append(a.strip())
    return out


def element_dialog(el: dict) -> str:
    """The title and text of the dialog, sheet or alert the element
    sits in (`Delete "Report 12"? This cannot be undone.`), or ""."""
    d = el.get("dialog")
    return d.strip() if isinstance(d, str) else ""


def command_element(cmd: "Command") -> dict | None:
    return cmd.args.get("element") if cmd.verb in ELEMENT_REF_VERBS else None


def element_text(cmd: "Command") -> str:
    """What an element id stands for: `button "Send"` (name capped at 80
    characters), or "" for other commands. Role and name come from the
    target app, so callers treat this as untrusted app text."""
    el = command_element(cmd)
    return element_describe(el) if el else ""


def describe_command(cmd: "Command") -> str:
    """The line plus what an element id stands for, for the confirmation pill
    and logs: `press #12 (button "Send")`."""
    what = element_text(cmd)
    return f"{cmd.raw} ({what})" if what else cmd.raw


@dataclass
class Command:
    verb: str
    args: dict[str, Any]
    raw: str
    index: int = 0
    # The line as the model wrote it, when `raw` was rewritten (coordinates
    # converted from the model's grid). Shown back to that model.
    source: str | None = None
    # Internal identity and pixel coordinates of one fully parsed gesture.
    # Not part of the line protocol or accepted from raw client commands.
    pen_path: tuple[tuple[int, int], ...] | None = field(default=None, repr=False, compare=False)

    def summary(self) -> str:
        return self.raw

    @property
    def as_written(self) -> str:
        return self.source or self.raw


@dataclass
class Rejected:
    raw: str
    reason: str
    index: int = 0


Parsed = Union[Command, Rejected]

_PREFIX = re.compile(r"^\s*(?:[-*•>]+\s*|\d+[.)]\s+|`+)?")
_NUM = r"-?\d+(?:\.\d+)?"
_SMART = str.maketrans({"“": '"', "”": '"', "„": '"', "‘": "'", "’": "'"})


def _unquote(text: str) -> str:
    s = text.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in "\"'":
        s = s[1:-1]
        out, i = [], 0
        while i < len(s):
            ch = s[i]
            if ch == "\\" and i + 1 < len(s):
                nxt = s[i + 1]
                out.append({"n": "\n", "t": "\t", '"': '"', "'": "'", "\\": "\\"}.get(nxt, "\\" + nxt))
                i += 2
                continue
            out.append(ch)
            i += 1
        return "".join(out)
    return s


def _unterminated_quote(text: str) -> bool:
    """True when `text` opens a quote that never closes (a cut-off line)."""
    s = text.strip()
    if not s or s[0] not in "\"'":
        return False
    i = 1
    while i < len(s):
        if s[i] == "\\":
            i += 2
            continue
        if s[i] == s[0]:
            return False
        i += 1
    return True


def _clean(line: str) -> str:
    s = line.translate(_SMART).strip()
    s = _PREFIX.sub("", s, count=1)
    s = s.rstrip("`").strip()
    # click(10, 20) / click 10,20 -> click 10 20
    s = re.sub(r"^([A-Za-z_]+)\((.*)\)\s*;?$", r"\1 \2", s)
    return s


def _nums(tokens: list[str], n: int) -> list[int] | None:
    if len(tokens) < n:
        return None
    out = []
    for t in tokens[:n]:
        if not re.fullmatch(_NUM, t):
            return None
        value = float(t)
        if not -(2**31) <= value <= 2**31 - 1:
            return None
        out.append(round(value))
    return out


def _label(tail: str) -> str | None:
    """An optional quoted label after a point: "" when absent, None when the
    tail is not one short quoted string."""
    tail = tail.strip()
    if tail.startswith(":"):
        tail = tail[1:].strip()
    if not tail:
        return ""
    if not (len(tail) >= 2 and tail[0] in "\"'" and tail[-1] == tail[0]):
        return None
    text = " ".join(_unquote(tail).split())
    if len(text) > MAX_LABEL_CHARS or not text.isprintable():
        return None
    return text


def _element_line(verb: str, verb_raw: str, verb_word: str, rest: str, raw: str, index: int, elements) -> Parsed | None:
    """`press #N`, `click #N`, `type #N "text"`, `focus #N`, `point #N "label"`."""

    def bad(reason: str) -> Rejected:
        return Rejected(raw=raw, reason=reason, index=index)

    m = _ELEMENT.match(rest)
    if not m:
        return None if verb_word[0].isupper() else bad(f"{verb} needs #N (an element id from the table)")
    n, tail = int(m.group(1)), m.group(2).strip()
    if not 1 <= n <= MAX_ELEMENT_ID:
        return bad(f"no element #{n} in the table")
    text = None
    label = None
    if verb == "point":
        label = _label(tail)
        if label is None:
            return bad('point #N takes an optional quoted label: point #N "label"')
        kind = "el_point"
    elif verb in {"press", "click"}:
        if verb_raw in {"rightclick", "right_click"} or tail:
            return bad("press #N takes no options; use coordinates for right or multiple clicks")
        kind = "el_press"
    elif verb == "focus":
        if tail:
            return bad("focus #N takes no options")
        kind = "el_focus"
    else:
        if tail.startswith(":"):
            tail = tail[1:].strip()
        if not (len(tail) >= 2 and tail[0] in "\"'" and tail[-1] == tail[0]):
            return bad('type #N needs quoted text: type #N "text"')
        text = _unquote(tail)
        if not text:
            return bad("type needs text")
        if len(text) > MAX_TYPE_CHARS:
            return bad(f"type text longer than {MAX_TYPE_CHARS} chars")
        kind = "el_type"
    if elements is None:
        return bad("no element table this turn; use coordinates")
    el = elements.get(n)
    if not isinstance(el, dict):
        return bad(f"no element #{n} in the table")
    if str(el.get("role", "")).casefold() == "ocrtext":
        return bad(f"element #{n} is a read-only OCR observation, not a control")
    if kind not in {"el_focus", "el_point"} and el.get("enabled") is False:
        return bad(f"element #{n} is disabled")
    args: dict[str, Any] = {"el": n, "element": el, "table": getattr(elements, "table", None)}
    if kind == "el_point":
        args["label"] = label or element_name(el)[:MAX_LABEL_CHARS]
        line = f"point #{n}" + (f" {quote(label)}" if label else "")
    elif text is None:
        line = f"{'focus' if kind == 'el_focus' else 'press'} #{n}"
    else:
        args["text"] = text
        line = f"type #{n} {quote(text)}"
    return Command(kind, args, line, index, source=raw if raw != line else None)


def parse_line(
    line: str, *, width: int | None = None, height: int | None = None, index: int = 0, elements=None
) -> Parsed | None:
    """Parse one line. Returns None for blank lines and prose.

    `elements`: the element table the model was shown this turn (anything
    with `.get(n) -> dict`, optionally `.table` for its id). Without it,
    element lines are rejected so the model falls back to coordinates.
    """
    s = _clean(line)
    if not s or s.startswith("#") or s.startswith("//"):
        return None
    m = re.match(r"([A-Za-z_]+)\b(.*)$", s)
    if not m:
        return None
    verb = m.group(1).lower()
    rest = m.group(2).strip()
    verb_raw = verb
    verb = VERB_ALIASES.get(verb, verb)
    if verb not in VERBS:
        return None
    # A capitalised prose sentence like "Move the mouse to..." has no numbers;
    # treat verb lines that clearly aren't commands as prose, not errors.
    raw = s

    def bad(reason: str) -> Rejected:
        return Rejected(raw=raw, reason=reason, index=index)

    def in_bounds(x: int, y: int) -> bool:
        if width is None or height is None:
            return x >= 0 and y >= 0
        return 0 <= x < width and 0 <= y < height

    verb_word = m.group(1)
    if verb == "ink":
        sub = re.match(r"([A-Za-z_]+)\b(.*)$", rest)
        sub_verb = draw.DRAW_ALIASES.get(sub.group(1).lower(), sub.group(1).lower()) if sub else ""
        if sub_verb not in INK_VERBS:
            return None if verb_word[0].isupper() else bad("ink needs a shape: box, circle, arrow, line, pen, clear...")
        verb, rest = sub_verb, sub.group(2).strip()

    if verb == "focus" or (verb in {"press", "click", "type", "point"} and rest.startswith("#")):
        return _element_line(verb, verb_raw, m.group(1), rest, raw, index, elements)

    if verb == "point" and re.match(_NUM, rest):
        # Guide mode: show a place (the pointer overlay flies there with a label).
        pm = re.match(rf"({_NUM})[\s,]+({_NUM})(.*)$", rest, re.S)
        xy = _nums([pm.group(1), pm.group(2)], 2) if pm else None
        if xy is None:
            return bad('point needs X Y: point X Y "label"')
        if not in_bounds(*xy):
            return bad(f"point {xy[0]},{xy[1]} outside screenshot")
        label = _label(pm.group(3))
        if label is None:
            return bad('point X Y takes an optional quoted label: point X Y "label"')
        return Command("point_at", {"x": xy[0], "y": xy[1], "label": label}, raw, index)

    if verb in INK_VERBS:
        return draw.parse(verb, verb_word, rest, raw, index, in_bounds, (width, height), elements, Command)

    if verb in STRING_VERBS:
        quoted = len(rest) >= 2 and rest[0] in "\"'" and rest[-1] == rest[0]
        if not quoted and m.group(1)[0].isupper():
            return None  # "Type the query into..." is prose, not a command
        if rest.startswith(":"):
            rest = rest[1:].strip()
        if _unterminated_quote(rest):
            return bad("unterminated quoted string")
        text = _unquote(rest)
        if verb in {"type"} and not text:
            return bad("type needs text")
        if verb == "type" and len(text) > MAX_TYPE_CHARS:
            return bad(f"type text longer than {MAX_TYPE_CHARS} chars")
        if verb == "point" and not (text.strip() and len(text) <= MAX_POINT_CHARS and text.isprintable()):
            return bad(f"point needs one short instruction (1-{MAX_POINT_CHARS} printable chars)")
        if verb == "open" and not (text.strip() and len(text) <= MAX_OPEN_CHARS and text.isprintable()):
            return bad(f"open needs an app or folder name (1-{MAX_OPEN_CHARS} printable chars)")
        return Command(verb, {"text": text}, raw, index)

    tokens = [t for t in re.split(r"[\s,]+", rest) if t]

    if verb in {"move", "double"}:
        xy = _nums(tokens, 2)
        if xy is None:
            return bad(f"{verb} needs X Y") if tokens and re.match(_NUM, tokens[0]) else None
        if not in_bounds(*xy):
            return bad(f"point {xy[0]},{xy[1]} outside screenshot")
        return Command(verb, {"x": xy[0], "y": xy[1]}, raw, index)

    if verb == "click":
        xy = _nums(tokens, 2)
        if xy is None:
            return bad("click needs X Y") if tokens and re.match(_NUM, tokens[0]) else None
        if not in_bounds(*xy):
            return bad(f"point {xy[0]},{xy[1]} outside screenshot")
        button = "right" if verb_raw in {"rightclick", "right_click"} else "left"
        count = 1
        for t in tokens[2:]:
            tl = t.lower()
            if tl in {"left", "right", "middle"}:
                button = tl
            elif re.fullmatch(r"x[1-3]", tl):
                count = int(tl[1:])
            else:
                return bad(f"unknown click option {t!r}")
        if not 1 <= count <= 3:
            return bad("click count must be 1-3")
        return Command("click", {"x": xy[0], "y": xy[1], "button": button, "count": count}, raw, index)

    if verb == "drag":
        # Two points drag in a straight line. More points (a pen stroke) are
        # one gesture along the whole polyline: down, every point, up.
        numbers = [t for t in tokens if re.fullmatch(_NUM, t)]
        v = _nums(tokens, len(numbers)) if len(numbers) == len(tokens) else None
        if v is None or len(v) < 4 or len(v) % 2 or len(v) > 2 * MAX_DRAG_POINTS:
            return bad(f"drag needs X1 Y1 X2 Y2 (up to {MAX_DRAG_POINTS} points)")
        points = list(zip(v[::2], v[1::2]))
        if not all(in_bounds(x, y) for x, y in points):
            return bad("drag point outside screenshot")
        args = {"x1": v[0], "y1": v[1], "x2": v[-2], "y2": v[-1]}
        if len(points) > 2:
            args["points"] = points
        return Command("drag", args, raw, index)

    if verb == "scroll":
        v = _nums(tokens, 4)
        if v is None:
            return bad("scroll needs X Y DX DY")
        if not in_bounds(v[0], v[1]):
            return bad("scroll point outside screenshot")
        return Command("scroll", {"x": v[0], "y": v[1], "dx": v[2], "dy": v[3]}, raw, index)

    if verb == "inspect":
        v = _nums(tokens, 4)
        if v is None:
            return bad("inspect needs X Y W H")
        if v[2] <= 0 or v[3] <= 0:
            return bad("inspect needs positive W H")
        return Command("inspect", {"x": v[0], "y": v[1], "w": v[2], "h": v[3]}, raw, index)

    if verb == "copy":
        v = _nums(tokens, 4)
        if v is None:
            return bad("copy needs X Y W H")
        if v[2] < MIN_COPY_PX or v[3] < MIN_COPY_PX:
            return bad(f"copy needs W and H of at least {MIN_COPY_PX}")
        if not in_bounds(v[0], v[1]):
            return bad("copy region starts outside screenshot")
        return Command("copy", {"x": v[0], "y": v[1], "w": v[2], "h": v[3]}, raw, index)

    if verb == "tile":
        pos_aliases = TILE_POSITIONS | set(TILE_ALIASES)
        if rest and rest[0] in "\"'":
            q = rest[0]
            i = 1
            while i < len(rest):
                if rest[i] == "\\":
                    i += 2
                    continue
                if rest[i] == q:
                    break
                i += 1
            if i >= len(rest) or rest[i] != q:
                return bad("unterminated quoted string")
            target = _unquote(rest[: i + 1])
            tail = rest[i + 1 :].strip().lower()
            pos = TILE_ALIASES.get(tail, tail)
            if not (target.strip() and len(target) <= MAX_OPEN_CHARS and target.isprintable()):
                return bad(f"tile needs an app name (1-{MAX_OPEN_CHARS} printable chars)")
            if pos not in TILE_POSITIONS:
                return bad('tile "App" needs left|right|top|bottom|max|center')
            return Command("tile", {"target": target, "position": pos}, f"tile {quote(target)} {pos}", index)
        if len(tokens) == 1 and tokens[0].lower() in pos_aliases:
            pos = TILE_ALIASES.get(tokens[0].lower(), tokens[0].lower())
            return Command("tile", {"position": pos}, f"tile {pos}", index)
        if verb_word[0].isupper():
            return None
        return bad('tile needs left|right|top|bottom|max|center or tile "App" <position>')

    if verb == "press":
        if not tokens:
            return bad("press needs KEY[+KEY]")
        combo = parse_combo(rest.replace(" ", "")) if "+" in rest else parse_combo(tokens[0])
        if combo is None:
            return bad(f"unknown key in {rest!r}")
        return Command("press", {"keys": combo}, raw, index)

    if verb in {"hold", "release"}:
        if not tokens:
            return bad(f"{verb} needs KEY")
        if tokens[0].lower() == "mouse":
            # hold mouse [left|right|middle] / release mouse: press or release a
            # button at the current pointer (pair with move for drags).
            button = tokens[1].lower() if len(tokens) > 1 else "left"
            if button not in {"left", "right", "middle"}:
                return bad(f"unknown mouse button {tokens[1]!r}")
            return Command(verb, {"key": "mouse", "button": button, "modifier": False}, raw, index)
        key = normalize_key(tokens[0])
        if key is None:
            if verb == "release" and tokens[0].lower() == "all":
                return Command("release", {"key": "all"}, raw, index)
            return bad(f"unknown key {tokens[0]!r}")
        return Command(verb, {"key": key, "modifier": key in MODIFIERS}, raw, index)

    if verb == "wait":
        v = _nums(tokens, 1)
        if v is None:
            return bad("wait needs MS")
        if not 0 <= v[0] <= MAX_WAIT_MS:
            return bad(f"wait must be 0-{MAX_WAIT_MS} ms")
        return Command("wait", {"ms": v[0]}, raw, index)

    if verb == "task":
        sub, _, tail = rest.partition(" ")
        sub = sub.lower()
        if sub == "add":
            if _unterminated_quote(tail):
                return bad("unterminated quoted string")
            text = _unquote(tail)
            if not text:
                return bad("task add needs text")
            return Command("task", {"op": "add", "text": text}, raw, index)
        if sub in {"activate", "done"}:
            tid = tail.strip().strip('"')
            if not re.fullmatch(r"[0-9]{1,18}", tid):
                return bad(f"task {sub} needs a numeric ID")
            return Command("task", {"op": sub, "id": int(tid)}, raw, index)
        return bad("task needs add|activate|done")

    return None


# --------------------------------------------------------------- coordinates
# How a model writes X and Y. "pixels": screenshot pixels (the grammar's
# native space). "norm1000": a 0-1000 grid over the screenshot, x then y,
# which Gemini models use whatever the prompt says. Lines in "norm1000" are
# validated on the grid, then converted to the frame's pixels (the whole
# display or the app crop, whichever the frame is) and rewritten, so the
# safety gate, the logs and the client only ever see pixels.
PIXELS, NORM1000 = "pixels", "norm1000"
COORDINATE_SPACES = (PIXELS, NORM1000)
GRID = 1000


def grid_to_px(value: int, size: int) -> int:
    """0-1000 grid -> [0, size - 1] pixels (same rule as Gemini computer use)."""
    v = max(0, min(GRID - 1, value))
    return max(0, min(size - 1, int(v / GRID * size)))


def grid_len_to_px(value: int, size: int) -> int:
    """A width or height on the grid -> pixels, at least 1."""
    return max(1, round(max(0, min(GRID, value)) / GRID * size))


def format_command(cmd: Command) -> str:
    """Canonical line for a pointer command (used after a coordinate change)."""
    if cmd.verb in draw.ALL_DRAW_VERBS:
        return draw.format_line(cmd)
    a = cmd.args
    if cmd.verb in {"move", "double"}:
        return f"{cmd.verb} {a['x']} {a['y']}"
    if cmd.verb == "click":
        tail = f" {a['button']}" + (f" x{a['count']}" if a["count"] > 1 else "")
        return f"click {a['x']} {a['y']}{tail}"
    if cmd.verb == "drag":
        if a.get("points"):
            return "drag " + " ".join(f"{x} {y}" for x, y in a["points"])
        return f"drag {a['x1']} {a['y1']} {a['x2']} {a['y2']}"
    if cmd.verb == "scroll":
        return f"scroll {a['x']} {a['y']} {a['dx']} {a['dy']}"
    if cmd.verb in RECT_VERBS:
        return f"{cmd.verb} {a['x']} {a['y']} {a['w']} {a['h']}"
    if cmd.verb == "tile":
        return f"tile {quote(a['target'])} {a['position']}" if a.get("target") else f"tile {a['position']}"
    if cmd.verb == "point_at":
        return f"point {a['x']} {a['y']}" + (f" {quote(a['label'])}" if a.get("label") else "")
    if cmd.verb == "circle":
        return f"circle {a['x']} {a['y']} {a['r']}"
    if cmd.verb == "arrow":
        return f"arrow {a['x1']} {a['y1']} {a['x2']} {a['y2']}"
    return cmd.raw


def grid_to_frame(cmd: Command, width: int, height: int) -> Parsed:
    """Convert a command written on the 0-1000 grid to frame pixels.

    Points, inspect and highlight sizes are scaled; a circle's radius is
    scaled by the mean of the frame's width and height (the grid stretches
    the two axes differently). Scroll amounts (DX DY) stay as they are, since
    the grammar defines them as an amount to scroll, not a place.
    """
    if cmd.verb in draw.ALL_DRAW_VERBS:
        return draw.to_frame(cmd, width, height)
    if cmd.verb not in COORD_VERBS:
        return cmd
    a = dict(cmd.args)
    for kx, ky in (("x", "y"), ("x1", "y1"), ("x2", "y2")):
        if kx in a:
            a[kx], a[ky] = grid_to_px(a[kx], width), grid_to_px(a[ky], height)
    if a.get("points"):
        a["points"] = [(grid_to_px(x, width), grid_to_px(y, height)) for x, y in a["points"]]
    if cmd.verb in RECT_VERBS:
        a["w"], a["h"] = grid_len_to_px(a["w"], width), grid_len_to_px(a["h"], height)
    if cmd.verb == "circle":
        a["r"] = grid_len_to_px(a["r"], round((width + height) / 2))
    out = Command(cmd.verb, a, cmd.raw, cmd.index, source=cmd.raw)
    out.raw = format_command(out)
    return out


@dataclass
class LineParser:
    """Feed streamed text; get complete, validated commands back immediately.

    `width`/`height` are the frame's pixel size. With `space="norm1000"` the
    model's numbers are read on a 0-1000 grid and converted to that size.
    """

    width: int | None = None
    height: int | None = None
    buffer: str = ""
    count: int = 0
    in_fence: bool = False
    prose: list[str] = field(default_factory=list)
    space: str = PIXELS
    elements: Any = None  # the element table shown to the model this turn
    native_pen: bool = False
    # The client draws a whole polyline from one `drag` line (capability
    # `drag.path`). Without it, a penpath becomes one straight drag per segment.
    path_drag: bool = True
    stroke_midpoint: bool = False
    _paths: int = 0
    batch_pen: bool = False
    join_edges: bool = True
    round_outlines: bool = True
    _batch: list[Command] = field(default_factory=list, init=False)
    _held_moves: list[Command] = field(default_factory=list, init=False)
    _discard_tail: bool = field(default=False, init=False)
    _in_script: bool = field(default=False, init=False)
    _script_lines: list[str] = field(default_factory=list, init=False)
    _script_chars: int = field(default=0, init=False)

    def __post_init__(self) -> None:
        if self.space not in COORDINATE_SPACES:
            raise ValueError(f"unknown coordinate space {self.space!r}; use one of {COORDINATE_SPACES}")
        if self.space == NORM1000 and not (self.width and self.height and self.width > 0 and self.height > 0):
            # Without the frame size, grid points cannot be converted and
            # would reach the client as if they were pixels.
            raise ValueError(f"{NORM1000} needs the frame width and height, got {self.width}x{self.height}")

    def feed(self, chunk: str) -> list[Parsed]:
        self.buffer += chunk
        out: list[Parsed] = []
        while "\n" in self.buffer:
            line, self.buffer = self.buffer.split("\n", 1)
            out.extend(self._accept(line))
        return out

    def flush(self) -> list[Parsed]:
        line, self.buffer = self.buffer, ""
        out = self._accept(line) if line.strip() else []
        return out + self._finish_batch()

    def _bad_batch(self, reason: str) -> list[Parsed]:
        # A stream ending mid-gesture must not post a mouse-down, run the
        # prefix of the drawing, or forward a stale "done" from its tail.
        self._batch.clear()
        self._held_moves.clear()
        self._in_script = False
        self._script_lines.clear()
        self._script_chars = 0
        self._discard_tail = True
        return [Rejected("drawing batch", reason + ". Replan with complete penpath lines.", self.count)]

    def _finish_batch(self) -> list[Parsed]:
        if self._in_script:
            return self._bad_batch("unterminated penscript")
        if self._held_moves:
            return self._bad_batch("incomplete mouse stroke")
        batch, self._batch = self._batch, []
        out: list[Parsed] = []
        i = 0
        while i < len(batch):
            first = batch[i]
            i += 1
            edge = self._edge(first)
            if edge is None:
                out.append(first)
                continue
            points = list(edge)
            # Never bridge gaps, cross a pen lift at a closed loop, or turn
            # a single UI drag (e.g. a shape tool's bounding box) into ink.
            while i < len(batch) and points[-1] != points[0]:
                nxt = self._edge(batch[i])
                if not nxt or nxt[0] != points[-1]:
                    break
                if len(points) >= MAX_DRAG_POINTS:
                    return self._bad_batch("too many connected vertices")
                points.append(nxt[1])
                i += 1
            if len(points) == 2:
                out.append(first)
                continue
            box = pen_geometry.ellipse_box(points) if self.round_outlines else None
            line = ("penellipse " + " ".join(map(str, box)) if box else
                    "penpath " + " ".join(f"{x} {y}" for x, y in points))
            stroke, = self._stroke(line)
            if isinstance(stroke, Rejected):
                return self._bad_batch(stroke.reason)
            out.append(stroke)
        return out

    @staticmethod
    def _edge(cmd: Command) -> tuple[pen_geometry.Point, pen_geometry.Point] | None:
        if cmd.verb != "drag" or cmd.pen_path or cmd.args.get("points"):
            return None
        # The original grid positions must match, not just rounded pixels.
        original = parse_line(cmd.source) if cmd.source else cmd
        if not isinstance(original, Command):
            return None
        a = original.args
        start, end = (a["x1"], a["y1"]), (a["x2"], a["y2"])
        return (start, end) if start != end else None

    def _accept(self, line: str) -> list[Parsed]:
        if self._discard_tail:
            return []
        can_batch = self.batch_pen and self.native_pen and self.path_drag and self.stroke_midpoint
        stripped = line.strip()
        marker = stripped.strip("`").strip().lower()
        if self._in_script:
            if marker in {"endscript", "end_penscript"}:
                self._in_script = False
                script_lines, self._script_lines, self._script_chars = self._script_lines, [], 0
                body = "\n".join(s for s in script_lines if not s.strip().startswith("```"))
                w = GRID + 1 if self.space == NORM1000 else (self.width or 0)
                h = GRID + 1 if self.space == NORM1000 else (self.height or 0)
                try:
                    strokes = pen_script.evaluate_pen_script(
                        body,
                        width=w,
                        height=h,
                        max_strokes=max(1, MAX_PEN_PATHS - self._paths),
                        max_points=MAX_DRAG_POINTS,
                    )
                except pen_script.PenScriptError as exc:
                    return self._bad_batch(str(exc))
                for pts in strokes:
                    parsed_stroke = self._stroke("penpath " + " ".join(f"{x} {y}" for x, y in pts))
                    if not parsed_stroke or isinstance(parsed_stroke[0], Rejected):
                        reason = parsed_stroke[0].reason if parsed_stroke else "invalid penscript stroke"
                        return self._bad_batch(reason)
                    self._batch.extend(parsed_stroke)
                return self._finish_batch()
            self._script_chars += len(line) + 1
            if self._script_chars > pen_script.MAX_SOURCE_CHARS:
                return self._bad_batch("penscript too long")
            self._script_lines.append(line)
            return []
        if can_batch and marker in {"penscript", "begin_penscript"}:
            if self._held_moves:
                return self._bad_batch("unexpected penscript inside a mouse stroke")
            self._in_script = True
            self._script_lines.clear()
            self._script_chars = 0
            return []
        parsed = self._line(line)
        if not can_batch:
            return parsed
        if not parsed:
            if self._held_moves and line.strip():
                return self._bad_batch("unexpected line inside a mouse stroke")
            return []
        cmd, = parsed
        if isinstance(cmd, Rejected):
            if self._batch or self._held_moves or line.lstrip().startswith(("penpath", "penellipse", "penbezier", "drag ")):
                return self._bad_batch(cmd.reason)
            return parsed
        mouse = cmd.verb in ("hold", "release") and cmd.args["key"] == "mouse"
        if self._held_moves:
            if cmd.verb == "move" and len(self._held_moves) < MAX_DRAG_POINTS:
                self._held_moves.append(cmd)
                return []
            if not (mouse and cmd.verb == "release" and cmd.args["button"] == "left"):
                return self._bad_batch("expected points and release mouse")
            # Use the original coordinate space. _stroke validates the entire
            # path, applies the common limits, and maps the grid exactly once.
            vertices: list[str] = []
            for move in self._held_moves:
                fields = re.split(r"[\s,]+", move.as_written)
                point = _nums(fields[1:], 2)
                if len(fields) != 3 or not point:
                    return self._bad_batch("invalid mouse vertex")
                vertices.extend(map(str, point))
            stroke, = self._stroke("penpath " + " ".join(vertices))
            if isinstance(stroke, Rejected):
                return self._bad_batch(stroke.reason)
            self._held_moves.clear()
            self._batch.append(stroke)
            return []
        if mouse:
            if (cmd.verb != "hold" or cmd.args["button"] != "left"
                    or not self._batch or self._batch[-1].verb != "move"):
                return self._bad_batch("expected a fresh stroke start and left mouse button")
            self._held_moves.append(self._batch.pop())
            return []
        if cmd.verb == "move" or cmd.pen_path or (self.join_edges and self._edge(cmd)):
            self._batch.append(cmd)
            return []
        # A tool action, question or completion is a boundary, never part
        # of a pen gesture. Each emitted stroke still goes through the gate.
        self.join_edges = False  # tool, modifier or context change: wait for a new observation
        pending = self._finish_batch()
        return pending if self._discard_tail else pending + parsed

    def _stroke(self, line: str) -> list[Parsed]:
        # Planner shorthand for one pen stroke: a single `drag` along the
        # whole polyline, drawn by the client in one go. Check the whole
        # polyline before producing anything.
        coords = line.split()[1:]
        if (self._paths >= MAX_PEN_PATHS or not 4 <= len(coords) <= 2 * MAX_DRAG_POINTS or len(coords) % 2
                or not all(re.fullmatch(r"[0-9]{1,5}", n) for n in coords)):
            return [Rejected(line, f"penpath requires 2-{MAX_DRAG_POINTS} points, up to {MAX_PEN_PATHS} paths a turn",
                             self.count)]
        points = [(int(x), int(y)) for x, y in zip(coords[::2], coords[1::2])]
        limits = (GRID + 1, GRID + 1) if self.space == NORM1000 else (self.width, self.height)
        if not all(size and n < size for point in points for n, size in zip(point, limits)):
            return [Rejected(line, "penpath outside frame", self.count)]
        verb = line.split(maxsplit=1)[0]
        if verb == "penbezier":
            if len(coords) != 8:
                return [Rejected(line, "penbezier needs start, two handles and end", self.count)]
            points = pen_geometry.cubic(points, MAX_DRAG_POINTS)
            if len(points) < 3:
                return [Rejected(line, "empty or too short penbezier", self.count)]
        elif verb == "penellipse":
            if len(coords) != 4:
                return [Rejected(line, "penellipse needs two opposite corners", self.count)]
            left, top, right, bottom = map(int, coords)
            if right - left < 2 or bottom - top < 2:
                return [Rejected(line, "penellipse needs a nonempty box from top left to bottom right", self.count)]
            # Work in the model's coordinate space. Every point stays inside
            # the validated box and follows the same conversion as penpath.
            points = []
            count = min(128, max(24, math.ceil(math.pi * max(right - left, bottom - top) / 7)))
            for i in range(count):
                angle = math.tau * i / count
                p = (round((left + right + (right - left) * math.cos(angle)) / 2),
                     round((top + bottom + (bottom - top) * math.sin(angle)) / 2))
                if not points or p != points[-1]:
                    points.append(p)
            if points[-1] != points[0]:
                points.append(points[0])
        elif self.stroke_midpoint and self.path_drag and len(points) == 2:
            # A normal two-point drag must never inherit drawing consent.
            # Add the midpoint only for a validated, explicit penpath, before
            # the safety check so the confirmed and executed lines agree.
            x1, y1, x2, y2 = map(int, coords)
            points.insert(1, ((x1 + x2) // 2, (y1 + y2) // 2))
        self._paths += 1
        if self.path_drag:
            parts = ["drag " + " ".join(f"{x} {y}" for x, y in points)]
        else:
            parts = [f"drag {a[0]} {a[1]} {b[0]} {b[1]}" for a, b in zip(points, points[1:])]
        commands: list[Command] = []
        for part in parts:
            for cmd in self._line(part):
                if not isinstance(cmd, Command) or cmd.verb != "drag":
                    return [Rejected(line, "invalid penpath", self.count)]
                commands.append(cmd)
        if not commands:
            return [Rejected(line, "invalid penpath", self.count)]
        first = commands[0].args
        path = (tuple(first["points"]) if first.get("points")
                else ((first["x1"], first["y1"]), *((c.args["x2"], c.args["y2"]) for c in commands)))
        for cmd in commands:
            cmd.pen_path = path
        return list(commands)

    def _line(self, line: str) -> list[Parsed]:
        stripped = line.strip()
        if stripped.startswith("```"):
            self.in_fence = not self.in_fence
            rest = stripped.lstrip("`").strip()
            # ```text  -> language tag, ignore; ```click 1 2``` -> command
            if not rest or re.fullmatch(r"[A-Za-z0-9_-]+", rest) and rest.lower() not in VERBS:
                return []
            line = rest
        if self.native_pen and re.match(r"^\s*(penpath|penellipse|penbezier)(?:\s|$)", line):
            return self._stroke(line.strip())
        if self.space == NORM1000:
            # Validate on the grid (0..1000 inclusive), then convert.
            p = parse_line(line, width=GRID + 1, height=GRID + 1, index=self.count, elements=self.elements)
            if isinstance(p, Command):
                p = grid_to_frame(p, self.width, self.height)
        else:
            p = parse_line(line, width=self.width, height=self.height, index=self.count, elements=self.elements)
        if p is None:
            if stripped:
                self.prose.append(stripped)
            return []
        self.count += 1
        return [p]


def parse_all(
    text: str, *, width: int | None = None, height: int | None = None, space: str = PIXELS, elements=None
) -> list[Parsed]:
    p = LineParser(width=width, height=height, space=space, elements=elements)
    return p.feed(text) + p.flush()


def coordinate_space(provider, override: str | None = None) -> str:
    """The space a planner writes coordinates in: `override` (config) when it
    names a space, else the provider's own `coordinate_space`, else pixels."""
    if override and override != "auto":
        if override not in COORDINATE_SPACES:
            raise ValueError(f"unknown coordinate space {override!r}; use auto or one of {COORDINATE_SPACES}")
        return override
    space = getattr(provider, "coordinate_space", PIXELS)
    return space if space in COORDINATE_SPACES else PIXELS


def model_space(model: str) -> str:
    """Convention by model id, for adapters that serve many vendors' models."""
    return NORM1000 if "gemini" in model.lower() else PIXELS
