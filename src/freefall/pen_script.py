"""Restricted pure-math AST interpreter for multi-stroke native drawing.

Never calls ``exec``, ``eval``, or ``compile``. Accepts only a small numeric
subset of Python syntax plus geometric drawing primitives, and outputs bounded
integer polylines in the planner's coordinate space so downstream validation,
scaling, safety checks, and execution remain unchanged.
"""

from __future__ import annotations

import ast
import math
from typing import Any

from . import pen_geometry

Point = tuple[int, int]

MAX_SOURCE_CHARS = 8_000
MAX_AST_NODES = 1_500
MAX_STEPS = 25_000
MAX_LOOP_ITERS = 2_000
MAX_CALL_DEPTH = 8
MAX_LIST_LEN = 500
MAX_RAW_STROKE_POINTS = 1_000
MAX_COORD_MAG = 1e6
MAX_EXPONENT = 16


class PenScriptError(ValueError):
    """Raised when a penscript fails validation, budget, or execution checks."""


class _Break(Exception):
    pass


class _Continue(Exception):
    pass


class _Return(Exception):
    def __init__(self, value: Any) -> None:
        self.value = value


class _MathNamespace:
    """Marker object for ``math.<name>`` attribute access without exposing module."""


_MATH_NS = _MathNamespace()
_MATH_CONSTANTS: dict[str, float] = {
    "pi": math.pi,
    "tau": math.tau,
    "e": math.e,
}
_MATH_FUNCS: dict[str, Any] = {
    "sin": math.sin,
    "cos": math.cos,
    "tan": math.tan,
    "asin": math.asin,
    "acos": math.acos,
    "atan": math.atan,
    "atan2": math.atan2,
    "hypot": math.hypot,
    "sqrt": math.sqrt,
    "dist": math.dist,
    "radians": math.radians,
    "degrees": math.degrees,
    "floor": math.floor,
    "ceil": math.ceil,
    "fabs": math.fabs,
}

_ALLOWED_STATEMENTS = (
    ast.Assign,
    ast.AugAssign,
    ast.For,
    ast.If,
    ast.Expr,
    ast.Pass,
    ast.Break,
    ast.Continue,
    ast.FunctionDef,
    ast.Return,
)
_ALLOWED_EXPRESSIONS = (
    ast.Constant,
    ast.Name,
    ast.Tuple,
    ast.List,
    ast.BinOp,
    ast.UnaryOp,
    ast.BoolOp,
    ast.Compare,
    ast.IfExp,
    ast.Call,
    ast.Subscript,
    ast.Slice,
    ast.ListComp,
    ast.comprehension,
    ast.Attribute,
)
_ALLOWED_BINOPS = (ast.Add, ast.Sub, ast.Mult, ast.Div, ast.FloorDiv, ast.Mod, ast.Pow)
_ALLOWED_UNARYOPS = (ast.UAdd, ast.USub, ast.Not)
_ALLOWED_BOOLOPS = (ast.And, ast.Or)
_ALLOWED_CMPOPS = (ast.Eq, ast.NotEq, ast.Lt, ast.LtE, ast.Gt, ast.GtE)


def _check_name(name: str) -> None:
    if not name or name.startswith("_"):
        raise PenScriptError(f"disallowed identifier: {name!r}")


def _check_number(value: Any, *, allow_bool: bool = False) -> float:
    if isinstance(value, bool):
        if allow_bool:
            return float(int(value))
        raise PenScriptError("boolean is not allowed where a number is required")
    if not isinstance(value, (int, float)):
        raise PenScriptError(f"expected number, got {type(value).__name__}")
    f = float(value)
    if not math.isfinite(f) or abs(f) > MAX_COORD_MAG:
        raise PenScriptError("number is non-finite or exceeds magnitude limit")
    return f


def _check_int(value: Any) -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        raise PenScriptError(f"expected integer, got {type(value).__name__}")
    if abs(value) > int(MAX_COORD_MAG):
        raise PenScriptError("integer exceeds magnitude limit")
    return value


def _check_result(value: Any) -> Any:
    if isinstance(value, bool) or value is None or isinstance(value, str):
        return value
    if isinstance(value, int):
        if abs(value) > MAX_COORD_MAG:
            raise PenScriptError("integer result exceeds magnitude limit")
        return value
    if isinstance(value, float):
        if not math.isfinite(value) or abs(value) > MAX_COORD_MAG:
            raise PenScriptError("float result is non-finite or exceeds magnitude limit")
        return value
    return value


def _dedupe(points: list[Point]) -> list[Point]:
    out: list[Point] = []
    for p in points:
        if not out or out[-1] != p:
            out.append(p)
    return out


def _resample(points: list[Point], limit: int) -> list[Point]:
    if len(points) <= limit:
        return points
    if len(points) > MAX_RAW_STROKE_POINTS:
        raise PenScriptError(f"stroke has too many points ({len(points)} > {MAX_RAW_STROKE_POINTS})")
    last = len(points) - 1
    out: list[Point] = []
    for i in range(limit):
        idx = round(i * last / (limit - 1))
        pt = points[idx]
        if not out or out[-1] != pt:
            out.append(pt)
    if out[-1] != points[-1]:
        out[-1] = points[-1]
    return out


def _validate_ast(tree: ast.Module) -> None:
    count = 0
    for node in ast.walk(tree):
        count += 1
        if count > MAX_AST_NODES:
            raise PenScriptError(f"penscript exceeds AST node limit ({MAX_AST_NODES})")
        if isinstance(node, ast.Module):
            continue
        if isinstance(node, _ALLOWED_STATEMENTS):
            if isinstance(node, ast.FunctionDef):
                _check_name(node.name)
                if node.decorator_list:
                    raise PenScriptError("decorators are not allowed in penscript")
                if node.args.vararg or node.args.kwarg or node.args.posonlyargs or node.args.kwonlyargs:
                    raise PenScriptError("only plain positional parameters are allowed in penscript")
                for arg in node.args.args:
                    _check_name(arg.arg)
                for default in node.args.defaults:
                    if not _is_safe_default(default):
                        raise PenScriptError("function defaults must be numeric, bool, str, or None constants")
            elif isinstance(node, ast.For):
                _validate_target(node.target)
                if node.orelse:
                    raise PenScriptError("for-else is not allowed in penscript")
            elif isinstance(node, ast.Assign):
                for target in node.targets:
                    _validate_target(target)
            elif isinstance(node, ast.AugAssign):
                if not isinstance(node.target, ast.Name):
                    raise PenScriptError("augmented assignment only supports plain variable names")
                _check_name(node.target.id)
                if not isinstance(node.op, _ALLOWED_BINOPS):
                    raise PenScriptError(f"disallowed operator: {type(node.op).__name__}")
            continue
        if isinstance(node, ast.arg):
            _check_name(node.arg)
            continue
        if isinstance(node, ast.arguments):
            continue
        if isinstance(node, ast.keyword):
            if node.arg is None:
                raise PenScriptError("**kwargs calls are not allowed in penscript")
            _check_name(node.arg)
            continue
        if isinstance(node, (ast.Load, ast.Store)):
            continue
        if isinstance(node, _ALLOWED_BINOPS + _ALLOWED_UNARYOPS + _ALLOWED_BOOLOPS + _ALLOWED_CMPOPS):
            continue
        if isinstance(node, _ALLOWED_EXPRESSIONS):
            if isinstance(node, ast.Constant):
                if not isinstance(node.value, (int, float, bool, type(None), str)):
                    raise PenScriptError(f"disallowed constant type: {type(node.value).__name__}")
            elif isinstance(node, ast.Name):
                _check_name(node.id)
            elif isinstance(node, ast.Attribute):
                _check_name(node.attr)
                if isinstance(node.value, ast.Name) and node.value.id == "math":
                    if node.attr not in _MATH_FUNCS and node.attr not in _MATH_CONSTANTS:
                        raise PenScriptError(f"disallowed math attribute: {node.attr!r}")
                elif node.attr != "append":
                    raise PenScriptError(f"disallowed attribute access: {node.attr!r}")
            elif isinstance(node, ast.comprehension):
                _validate_target(node.target)
                if node.is_async:
                    raise PenScriptError("async comprehensions are not allowed in penscript")
            continue
        raise PenScriptError(f"disallowed syntax: {type(node).__name__}")


def _is_safe_default(node: ast.AST) -> bool:
    if isinstance(node, ast.Constant):
        return isinstance(node.value, (int, float, bool, type(None), str))
    if isinstance(node, ast.UnaryOp) and isinstance(node.op, (ast.UAdd, ast.USub)):
        return isinstance(node.operand, ast.Constant) and isinstance(node.operand.value, (int, float))
    return False


def _validate_target(target: ast.AST) -> None:
    if isinstance(target, ast.Name):
        _check_name(target.id)
    elif isinstance(target, ast.Tuple):
        if not target.elts:
            raise PenScriptError("empty tuple assignment target")
        for elt in target.elts:
            _validate_target(elt)
    else:
        raise PenScriptError(f"disallowed assignment target: {type(target).__name__}")


class _UserFunction:
    def __init__(self, node: ast.FunctionDef, closure: dict[str, Any]) -> None:
        self.node = node
        self.closure = closure


class _Interpreter:
    def __init__(self, *, width: int, height: int, max_strokes: int, max_points: int) -> None:
        self.width = width
        self.height = height
        self.max_strokes = max_strokes
        self.max_points = max_points
        self.steps = 0
        self.depth = 0
        self.strokes: list[list[Point]] = []
        self.builtins = self._build_env()

    def _tick(self, amount: int = 1) -> None:
        self.steps += amount
        if self.steps > MAX_STEPS:
            raise PenScriptError(f"penscript exceeded step budget ({MAX_STEPS})")

    def _push_stroke(self, points: list[Point]) -> None:
        if len(self.strokes) >= self.max_strokes:
            raise PenScriptError(f"penscript exceeded max strokes ({self.max_strokes})")
        clean = _dedupe(points)
        if len(clean) < 2:
            raise PenScriptError("stroke requires at least 2 distinct points")
        if len(clean) > self.max_points:
            clean = _resample(clean, self.max_points)
        if len(clean) < 2:
            raise PenScriptError("stroke requires at least 2 distinct points")
        self.strokes.append(clean)

    def _as_point(self, item: Any) -> Point:
        if not isinstance(item, (tuple, list)) or len(item) != 2:
            raise PenScriptError("each point must be a 2-element (x, y) pair")
        x = round(_check_number(item[0]))
        y = round(_check_number(item[1]))
        return (x, y)

    def _as_points(self, seq: Any) -> list[Point]:
        if not isinstance(seq, (list, tuple)):
            raise PenScriptError("expected a sequence of points")
        if len(seq) > MAX_RAW_STROKE_POINTS:
            raise PenScriptError(f"point sequence too long ({len(seq)} > {MAX_RAW_STROKE_POINTS})")
        return [self._as_point(p) for p in seq]

    def _safe_range(self, *args: Any) -> range:
        if not 1 <= len(args) <= 3:
            raise PenScriptError("range expects 1 to 3 integer arguments")
        ints = [_check_int(a) for a in args]
        if len(ints) == 3 and ints[2] == 0:
            raise PenScriptError("range step must not be zero")
        r = range(*ints)
        if len(r) > MAX_LOOP_ITERS:
            raise PenScriptError(f"range length exceeds limit ({MAX_LOOP_ITERS})")
        return r

    def _safe_zip(self, *args: Any) -> list[tuple[Any, ...]]:
        if not args:
            return []
        for seq in args:
            if not isinstance(seq, (list, tuple, range)):
                raise PenScriptError("zip expects list, tuple, or range arguments")
        out = list(zip(*args))
        if len(out) > MAX_LIST_LEN:
            raise PenScriptError(f"zip result exceeds limit ({MAX_LIST_LEN})")
        return out

    def _safe_enumerate(self, seq: Any, start: int = 0) -> list[tuple[int, Any]]:
        if not isinstance(seq, (list, tuple, range)):
            raise PenScriptError("enumerate expects list, tuple, or range")
        if len(seq) > MAX_LIST_LEN:
            raise PenScriptError(f"enumerate input exceeds limit ({MAX_LIST_LEN})")
        return list(enumerate(seq, _check_int(start)))

    def _safe_sum(self, seq: Any, start: Any = 0) -> Any:
        if not isinstance(seq, (list, tuple, range)):
            raise PenScriptError("sum expects list, tuple, or range")
        if len(seq) > MAX_LIST_LEN:
            raise PenScriptError(f"sum input exceeds limit ({MAX_LIST_LEN})")
        total = _check_number(start)
        for item in seq:
            total = _check_number(total + _check_number(item))
        return total

    def _safe_min_max(self, fn: Any, *args: Any) -> Any:
        if len(args) == 1 and isinstance(args[0], (list, tuple, range)):
            seq = args[0]
            if not seq or len(seq) > MAX_LIST_LEN:
                raise PenScriptError("sequence must be non-empty and within length limit")
            vals = [_check_number(v) for v in seq]
            return fn(vals)
        if not args or len(args) > MAX_LIST_LEN:
            raise PenScriptError("invalid argument count")
        return fn(_check_number(v) for v in args)

    def _prim_stroke(self, pts: Any) -> None:
        self._push_stroke(self._as_points(pts))

    def _prim_line(self, x1: Any, y1: Any, x2: Any, y2: Any) -> None:
        self._push_stroke([(round(_check_number(x1)), round(_check_number(y1))),
                           (round(_check_number(x2)), round(_check_number(y2)))])

    def _prim_ellipse(self, cx: Any, cy: Any, rx: Any, ry: Any, steps: Any = None) -> None:
        fcx, fcy = _check_number(cx), _check_number(cy)
        frx, fry = _check_number(rx), _check_number(ry)
        if frx <= 0 or fry <= 0:
            raise PenScriptError("ellipse radii must be positive")
        if steps is None:
            approx = math.pi * max(2 * frx, 2 * fry)
            n = min(128, self.max_points - 1, max(24, math.ceil(approx / 7)))
        else:
            n = _check_int(steps)
            if not 6 <= n <= self.max_points - 1:
                raise PenScriptError(f"ellipse steps must be 6..{self.max_points - 1}")
        pts = [(round(fcx + frx * math.cos(math.tau * i / n)),
                round(fcy + fry * math.sin(math.tau * i / n))) for i in range(n)]
        pts = _dedupe(pts)
        if pts and pts[-1] != pts[0]:
            pts.append(pts[0])
        self._push_stroke(pts)

    def _prim_circle(self, cx: Any, cy: Any, r: Any, steps: Any = None) -> None:
        self._prim_ellipse(cx, cy, r, r, steps=steps)

    def _prim_ellipse_box(self, x1: Any, y1: Any, x2: Any, y2: Any, steps: Any = None) -> None:
        l, t, r, b = _check_number(x1), _check_number(y1), _check_number(x2), _check_number(y2)
        if r <= l or b <= t:
            raise PenScriptError("ellipse_box requires x2 > x1 and y2 > y1")
        self._prim_ellipse((l + r) / 2, (t + b) / 2, (r - l) / 2, (b - t) / 2, steps=steps)

    def _prim_arc(self, cx: Any, cy: Any, rx: Any, ry: Any, start_deg: Any, end_deg: Any, steps: Any = None) -> None:
        fcx, fcy = _check_number(cx), _check_number(cy)
        frx, fry = _check_number(rx), _check_number(ry)
        if frx <= 0 or fry <= 0:
            raise PenScriptError("arc radii must be positive")
        a0 = math.radians(_check_number(start_deg))
        a1 = math.radians(_check_number(end_deg))
        if abs(a1 - a0) > 4 * math.tau:
            raise PenScriptError("arc angle span is too large")
        if steps is None:
            arc_len = abs(a1 - a0) * max(frx, fry)
            n = min(128, self.max_points - 1, max(12, math.ceil(arc_len / 7)))
        else:
            n = _check_int(steps)
            if not 2 <= n <= self.max_points - 1:
                raise PenScriptError(f"arc steps must be 2..{self.max_points - 1}")
        pts = [(round(fcx + frx * math.cos(a0 + (a1 - a0) * i / n)),
                round(fcy + fry * math.sin(a0 + (a1 - a0) * i / n))) for i in range(n + 1)]
        self._push_stroke(pts)

    def _prim_bezier(self, x1: Any, y1: Any, cx1: Any, cy1: Any, cx2: Any, cy2: Any, x2: Any, y2: Any) -> None:
        ctrl = [
            (round(_check_number(x1)), round(_check_number(y1))),
            (round(_check_number(cx1)), round(_check_number(cy1))),
            (round(_check_number(cx2)), round(_check_number(cy2))),
            (round(_check_number(x2)), round(_check_number(y2))),
        ]
        pts = pen_geometry.cubic(ctrl, self.max_points)
        self._push_stroke(pts)

    def _prim_rect(self, x: Any, y: Any, w: Any, h: Any) -> None:
        fx, fy, fw, fh = _check_number(x), _check_number(y), _check_number(w), _check_number(h)
        if fw <= 0 or fh <= 0:
            raise PenScriptError("rect width and height must be positive")
        x0, y0, x1, y1 = round(fx), round(fy), round(fx + fw), round(fy + fh)
        self._push_stroke([(x0, y0), (x1, y0), (x1, y1), (x0, y1), (x0, y0)])

    def _prim_polygon(self, pts: Any) -> None:
        vertices = _dedupe(self._as_points(pts))
        if len(vertices) < 3:
            raise PenScriptError("polygon requires at least 3 vertices")
        if vertices[-1] != vertices[0]:
            vertices.append(vertices[0])
        self._push_stroke(vertices)

    def _build_env(self) -> dict[str, Any]:
        env: dict[str, Any] = {
            "W": self.width,
            "width": self.width,
            "H": self.height,
            "height": self.height,
            "math": _MATH_NS,
            **_MATH_CONSTANTS,
            **_MATH_FUNCS,
            "range": self._safe_range,
            "len": len,
            "min": lambda *a: self._safe_min_max(min, *a),
            "max": lambda *a: self._safe_min_max(max, *a),
            "abs": lambda x: abs(_check_number(x)),
            "round": lambda x, *rest: round(_check_number(x), *(_check_int(r) for r in rest[:1])),
            "int": lambda x: int(_check_number(x, allow_bool=True)),
            "float": lambda x: _check_number(x, allow_bool=True),
            "sum": self._safe_sum,
            "enumerate": self._safe_enumerate,
            "zip": self._safe_zip,
            "stroke": self._prim_stroke,
            "path": self._prim_stroke,
            "polyline": self._prim_stroke,
            "line": self._prim_line,
            "ellipse": self._prim_ellipse,
            "circle": self._prim_circle,
            "ellipse_box": self._prim_ellipse_box,
            "arc": self._prim_arc,
            "bezier": self._prim_bezier,
            "rect": self._prim_rect,
            "polygon": self._prim_polygon,
        }
        return env

    def _assign(self, target: ast.AST, value: Any, env: dict[str, Any]) -> None:
        if isinstance(target, ast.Name):
            env[target.id] = value
            return
        if isinstance(target, ast.Tuple):
            if not isinstance(value, (list, tuple)) or len(value) != len(target.elts):
                raise PenScriptError("unpack length mismatch")
            for elt, item in zip(target.elts, value):
                self._assign(elt, item, env)
            return
        raise PenScriptError(f"disallowed assignment target: {type(target).__name__}")

    def _eval_binop(self, op: ast.operator, left: Any, right: Any) -> Any:
        if isinstance(op, ast.Add):
            if isinstance(left, (list, tuple)) and isinstance(right, (list, tuple)) and type(left) is type(right):
                if len(left) + len(right) > MAX_LIST_LEN:
                    raise PenScriptError(f"sequence exceeds limit ({MAX_LIST_LEN})")
                return left + right
            if isinstance(left, str) and isinstance(right, str):
                if len(left) + len(right) > MAX_SOURCE_CHARS:
                    raise PenScriptError("string exceeds limit")
                return left + right
            return _check_result(_check_number(left, allow_bool=True) + _check_number(right, allow_bool=True))
        if isinstance(op, ast.Mult):
            if isinstance(left, (list, tuple, str)) and isinstance(right, int) and not isinstance(right, bool):
                if right < 0 or len(left) * right > MAX_LIST_LEN:
                    raise PenScriptError("sequence repetition exceeds limit")
                return left * right
            if isinstance(right, (list, tuple, str)) and isinstance(left, int) and not isinstance(left, bool):
                if left < 0 or len(right) * left > MAX_LIST_LEN:
                    raise PenScriptError("sequence repetition exceeds limit")
                return right * left
            return _check_result(_check_number(left, allow_bool=True) * _check_number(right, allow_bool=True))
        a = _check_number(left, allow_bool=True)
        b = _check_number(right, allow_bool=True)
        if isinstance(op, ast.Sub):
            return _check_result(a - b)
        if isinstance(op, ast.Div):
            if b == 0:
                raise PenScriptError("division by zero")
            return _check_result(a / b)
        if isinstance(op, ast.FloorDiv):
            if b == 0:
                raise PenScriptError("division by zero")
            return _check_result(a // b)
        if isinstance(op, ast.Mod):
            if b == 0:
                raise PenScriptError("modulo by zero")
            return _check_result(a % b)
        if isinstance(op, ast.Pow):
            if abs(b) > MAX_EXPONENT:
                raise PenScriptError(f"exponent exceeds limit ({MAX_EXPONENT})")
            if a < 0 and not float(b).is_integer():
                raise PenScriptError("negative base with fractional exponent")
            try:
                return _check_result(a**b)
            except OverflowError as exc:
                raise PenScriptError("power overflow") from exc
        raise PenScriptError(f"disallowed operator: {type(op).__name__}")

    def _eval_call(self, node: ast.Call, env: dict[str, Any]) -> Any:
        if isinstance(node.func, ast.Attribute):
            owner = self._eval(node.func.value, env)
            attr = node.func.attr
            if isinstance(owner, _MathNamespace) and attr in _MATH_FUNCS:
                fn = _MATH_FUNCS[attr]
                args = [self._eval(a, env) for a in node.args]
                if node.keywords:
                    raise PenScriptError("keyword arguments are not supported on math functions")
                try:
                    return _check_result(fn(*args))
                except (TypeError, ValueError, OverflowError) as exc:
                    raise PenScriptError(f"math.{attr} failed: {exc}") from exc
            if isinstance(owner, list) and attr == "append":
                if node.keywords or len(node.args) != 1:
                    raise PenScriptError("list.append takes exactly one positional argument")
                if len(owner) >= MAX_LIST_LEN:
                    raise PenScriptError(f"list exceeds limit ({MAX_LIST_LEN})")
                owner.append(self._eval(node.args[0], env))
                return None
            raise PenScriptError(f"disallowed method call: {attr!r}")

        fn = self._eval(node.func, env)
        args = [self._eval(a, env) for a in node.args]
        kwargs = {kw.arg: self._eval(kw.value, env) for kw in node.keywords if kw.arg is not None}
        if isinstance(fn, _UserFunction):
            if self.depth >= MAX_CALL_DEPTH:
                raise PenScriptError(f"function recursion exceeds limit ({MAX_CALL_DEPTH})")
            fnode = fn.node
            params = [a.arg for a in fnode.args.args]
            defaults = [self._eval(d, fn.closure) for d in fnode.args.defaults]
            bound: dict[str, Any] = dict(fn.closure)
            min_args = len(params) - len(defaults)
            if len(args) > len(params):
                raise PenScriptError(f"{fnode.name} takes at most {len(params)} arguments")
            for name, val in zip(params, args):
                bound[name] = val
            for name, val in kwargs.items():
                if name not in params:
                    raise PenScriptError(f"unexpected argument {name!r} for {fnode.name}")
                if name in bound and name in params[: len(args)]:
                    raise PenScriptError(f"multiple values for argument {name!r}")
                bound[name] = val
            for i in range(len(defaults)):
                pname = params[min_args + i]
                if pname not in bound:
                    bound[pname] = defaults[i]
            for pname in params:
                if pname not in bound:
                    raise PenScriptError(f"missing argument {pname!r} for {fnode.name}")
            self.depth += 1
            try:
                self._exec_block(fnode.body, bound)
            except _Return as ret:
                return ret.value
            finally:
                self.depth -= 1
            return None
        if callable(fn):
            try:
                return _check_result(fn(*args, **kwargs))
            except PenScriptError:
                raise
            except (TypeError, ValueError, OverflowError) as exc:
                raise PenScriptError(f"call failed: {exc}") from exc
        raise PenScriptError("object is not callable")

    def _eval(self, node: ast.AST, env: dict[str, Any]) -> Any:
        self._tick()
        if isinstance(node, ast.Constant):
            return node.value
        if isinstance(node, ast.Name):
            if node.id not in env:
                raise PenScriptError(f"unknown name: {node.id!r}")
            return env[node.id]
        if isinstance(node, ast.Tuple):
            if len(node.elts) > MAX_LIST_LEN:
                raise PenScriptError(f"tuple exceeds limit ({MAX_LIST_LEN})")
            return tuple(self._eval(e, env) for e in node.elts)
        if isinstance(node, ast.List):
            if len(node.elts) > MAX_LIST_LEN:
                raise PenScriptError(f"list exceeds limit ({MAX_LIST_LEN})")
            return [self._eval(e, env) for e in node.elts]
        if isinstance(node, ast.BinOp):
            return self._eval_binop(node.op, self._eval(node.left, env), self._eval(node.right, env))
        if isinstance(node, ast.UnaryOp):
            val = self._eval(node.operand, env)
            if isinstance(node.op, ast.Not):
                return not bool(val)
            num = _check_number(val, allow_bool=True)
            return _check_result(+num if isinstance(node.op, ast.UAdd) else -num)
        if isinstance(node, ast.BoolOp):
            if isinstance(node.op, ast.And):
                res: Any = True
                for value in node.values:
                    res = self._eval(value, env)
                    if not res:
                        return res
                return res
            res = False
            for value in node.values:
                res = self._eval(value, env)
                if res:
                    return res
            return res
        if isinstance(node, ast.Compare):
            left = self._eval(node.left, env)
            for op, comp in zip(node.ops, node.comparators):
                right = self._eval(comp, env)
                if isinstance(op, ast.Eq):
                    ok = left == right
                elif isinstance(op, ast.NotEq):
                    ok = left != right
                elif isinstance(op, ast.Lt):
                    ok = left < right
                elif isinstance(op, ast.LtE):
                    ok = left <= right
                elif isinstance(op, ast.Gt):
                    ok = left > right
                elif isinstance(op, ast.GtE):
                    ok = left >= right
                else:
                    raise PenScriptError(f"disallowed comparison: {type(op).__name__}")
                if not ok:
                    return False
                left = right
            return True
        if isinstance(node, ast.IfExp):
            return self._eval(node.body if self._eval(node.test, env) else node.orelse, env)
        if isinstance(node, ast.Call):
            return self._eval_call(node, env)
        if isinstance(node, ast.Attribute):
            owner = self._eval(node.value, env)
            if isinstance(owner, _MathNamespace):
                if node.attr in _MATH_CONSTANTS:
                    return _MATH_CONSTANTS[node.attr]
                if node.attr in _MATH_FUNCS:
                    raise PenScriptError(f"math.{node.attr} must be called directly")
            raise PenScriptError(f"disallowed attribute access: {node.attr!r}")
        if isinstance(node, ast.Subscript):
            seq = self._eval(node.value, env)
            if not isinstance(seq, (list, tuple, range)):
                raise PenScriptError("subscript only supports list, tuple, or range")
            if isinstance(node.slice, ast.Slice):
                lo = _check_int(self._eval(node.slice.lower, env)) if node.slice.lower is not None else None
                hi = _check_int(self._eval(node.slice.upper, env)) if node.slice.upper is not None else None
                st = _check_int(self._eval(node.slice.step, env)) if node.slice.step is not None else None
                if st == 0:
                    raise PenScriptError("slice step must not be zero")
                return seq[slice(lo, hi, st)]
            idx = _check_int(self._eval(node.slice, env))
            try:
                return seq[idx]
            except IndexError as exc:
                raise PenScriptError("index out of range") from exc
        if isinstance(node, ast.ListComp):
            out: list[Any] = []
            self._eval_comp(node.generators, 0, node.elt, dict(env), out)
            return out
        raise PenScriptError(f"disallowed expression: {type(node).__name__}")

    def _eval_comp(self, gens: list[ast.comprehension], idx: int, elt: ast.AST, env: dict[str, Any], out: list[Any]) -> None:
        gen = gens[idx]
        iterable = self._eval(gen.iter, env)
        if not isinstance(iterable, (list, tuple, range)):
            raise PenScriptError("comprehension expects list, tuple, or range")
        if len(iterable) > MAX_LOOP_ITERS:
            raise PenScriptError(f"loop exceeds limit ({MAX_LOOP_ITERS})")
        for item in iterable:
            self._tick()
            self._assign(gen.target, item, env)
            if not all(bool(self._eval(cond, env)) for cond in gen.ifs):
                continue
            if idx + 1 < len(gens):
                self._eval_comp(gens, idx + 1, elt, env, out)
            else:
                if len(out) >= MAX_LIST_LEN:
                    raise PenScriptError(f"list comprehension exceeds limit ({MAX_LIST_LEN})")
                out.append(self._eval(elt, env))

    def _exec_stmt(self, stmt: ast.stmt, env: dict[str, Any]) -> None:
        self._tick()
        if isinstance(stmt, ast.Pass):
            return
        if isinstance(stmt, ast.Break):
            raise _Break()
        if isinstance(stmt, ast.Continue):
            raise _Continue()
        if isinstance(stmt, ast.Return):
            raise _Return(self._eval(stmt.value, env) if stmt.value is not None else None)
        if isinstance(stmt, ast.Expr):
            self._eval(stmt.value, env)
            return
        if isinstance(stmt, ast.Assign):
            val = self._eval(stmt.value, env)
            for target in stmt.targets:
                self._assign(target, val, env)
            return
        if isinstance(stmt, ast.AugAssign):
            assert isinstance(stmt.target, ast.Name)
            if stmt.target.id not in env:
                raise PenScriptError(f"unknown name: {stmt.target.id!r}")
            env[stmt.target.id] = self._eval_binop(stmt.op, env[stmt.target.id], self._eval(stmt.value, env))
            return
        if isinstance(stmt, ast.If):
            branch = stmt.body if self._eval(stmt.test, env) else stmt.orelse
            self._exec_block(branch, env)
            return
        if isinstance(stmt, ast.For):
            iterable = self._eval(stmt.iter, env)
            if not isinstance(iterable, (list, tuple, range)):
                raise PenScriptError("for loop expects list, tuple, or range")
            if len(iterable) > MAX_LOOP_ITERS:
                raise PenScriptError(f"loop exceeds limit ({MAX_LOOP_ITERS})")
            for item in iterable:
                self._tick()
                self._assign(stmt.target, item, env)
                try:
                    self._exec_block(stmt.body, env)
                except _Continue:
                    continue
                except _Break:
                    break
            return
        if isinstance(stmt, ast.FunctionDef):
            fn = _UserFunction(stmt, env)
            env[stmt.name] = fn
            return
        raise PenScriptError(f"disallowed statement: {type(stmt).__name__}")

    def _exec_block(self, stmts: list[ast.stmt], env: dict[str, Any]) -> None:
        for stmt in stmts:
            self._exec_stmt(stmt, env)


def evaluate_pen_script(
    source: str,
    *,
    width: int,
    height: int,
    max_strokes: int = 40,
    max_points: int = 200,
) -> list[list[Point]]:
    """Run a restricted geometric drawing script and return validated strokes."""
    if not isinstance(source, str):
        raise PenScriptError("penscript must be text")
    if len(source) > MAX_SOURCE_CHARS:
        raise PenScriptError(f"penscript exceeds length limit ({MAX_SOURCE_CHARS})")
    if not width or not height or width <= 0 or height <= 0:
        raise PenScriptError("penscript requires positive frame width and height")
    try:
        tree = ast.parse(source, mode="exec")
    except SyntaxError as exc:
        raise PenScriptError(f"penscript syntax error: {exc.msg}") from exc
    _validate_ast(tree)
    interp = _Interpreter(width=width, height=height, max_strokes=max_strokes, max_points=max_points)
    try:
        interp._exec_block(tree.body, interp.builtins)
    except (_Break, _Continue, _Return) as exc:
        raise PenScriptError("unexpected control transfer at top level") from exc
    if not interp.strokes:
        raise PenScriptError("penscript produced no strokes")
    if len(interp.strokes) > max_strokes:
        raise PenScriptError(f"penscript exceeded max strokes ({max_strokes})")
    for stroke in interp.strokes:
        if not 2 <= len(stroke) <= max_points:
            raise PenScriptError(f"stroke must have 2..{max_points} points")
        for x, y in stroke:
            if not (0 <= x < width and 0 <= y < height):
                raise PenScriptError(f"penscript point ({x}, {y}) outside frame {width}x{height}")
    return interp.strokes
