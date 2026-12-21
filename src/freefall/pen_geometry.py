"""Geometry for native ink. Operate in the planner's coordinates before scaling."""
from __future__ import annotations

import math

Point = tuple[int, int]


def ellipse_box(vertices: list[Point]) -> tuple[int, int, int, int] | None:
    """Recognise a sparse convex loop that goes around an axis-aligned oval once."""
    if not 9 <= len(vertices) <= 33 or vertices[0] != vertices[-1]:
        return None
    ring = vertices[:-1]
    xs, ys = zip(*ring)
    l, t, r, b = min(xs), min(ys), max(xs), max(ys)
    if min(r - l, b - t) < 8:
        return None
    unit = [((2*x-l-r)/(r-l), (2*y-t-b)/(b-t)) for x, y in ring]
    radii = [math.hypot(x, y) for x, y in unit]
    # A sparse oval may touch its box between vertices. Allow for that,
    # but reject corners, indents and loops with a missing angular sector.
    if min(radii) < .89 or max(radii) > 1.21 or max(radii) - min(radii) > .15:
        return None
    sweep = 0.0
    for i, (x, y) in enumerate(unit):
        px, py = unit[i - 1]
        nx, ny = unit[(i + 1) % len(unit)]
        angle = math.atan2(x * ny - y * nx, x * nx + y * ny)
        turn = (x - px) * (ny - y) - (y - py) * (nx - x)
        if turn * angle <= 0 or angle * sweep < 0 or abs(angle) > math.radians(66):
            return None
        sweep += angle
    return (l, t, r, b) if math.isclose(abs(sweep), math.tau) else None


def cubic(points: list[Point], limit: int) -> list[Point]:
    """Sample a cubic Bézier with exact endpoints inside its control hull."""
    length = sum(math.dist(a, b) for a, b in zip(points, points[1:]))
    steps = 2 * min((limit - 1) // 2, max(12, math.ceil(length / 8)))
    out: list[Point] = []
    for i in range(steps + 1):
        u = steps - i
        weights = (u**3, 3*u*u*i, 3*u*i*i, i**3)
        x, y = (round(sum(w*v for w, v in zip(weights, axis)) / steps**3) for axis in zip(*points))
        if not out or out[-1] != (x, y):
            out.append((x, y))
    return out
