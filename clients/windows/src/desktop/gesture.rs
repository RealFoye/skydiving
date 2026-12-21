//! A single, reviewed gesture. Coordinates are thousandths of the selected
//! window, never desktop pixels. No arbitrary text, shortcuts or input loops.
use super::Issue;
use freefall_client_core::{lines::Button, plan::PlannedEvent};

pub const SAFE_KEYS: &[&str] = &[
    "tab", "left", "right", "up", "down", "home", "end", "pageup", "pagedown",
];
pub const MAX_SCROLL: i32 = 12;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Gesture {
    Point([i32; 2]),
    Drag([i32; 2], [i32; 2]),
    Stroke(Vec<[i32; 2]>),
    Scroll([i32; 2], i32),
    Key(&'static str),
}

pub fn requested(s: &str) -> Option<&'static str> {
    let s = s.trim();
    for (prefix, op) in [
        ("视觉点击", "point"),
        ("视觉拖动", "drag"),
        ("视觉滚动", "scroll"),
        ("visual click ", "point"),
        ("visual drag ", "drag"),
        ("visual scroll ", "scroll"),
    ] {
        if s.strip_prefix(prefix).is_some_and(|rest| !rest.trim().is_empty()) {
            return Some(op);
        }
    }
    None
}

pub fn map_point([u, v]: [i32; 2], [x, y, right, bottom]: [i32; 4]) -> Result<[i32; 2], Issue> {
    if [x, y, right, bottom].iter().any(|n| n.unsigned_abs() > 100000) {
        return Err(Issue::Stale);
    }
    let (w, h) = (right - x, bottom - y);
    if !(32..=16000).contains(&w) || !(32..=16000).contains(&h) {
        return Err(Issue::Stale);
    }
    if !(1..1000).contains(&u) || !(1..1000).contains(&v) {
        return Err(Issue::InvalidPlan);
    }
    Ok([x + w * u / 1000, y + h * v / 1000])
}

pub fn guide_box(at: [i32; 2], bounds: [i32; 4]) -> Result<[i32; 4], Issue> {
    let [px, py] = map_point(at, bounds)?;
    let r = 22;
    Ok([
        (px - r).max(bounds[0]),
        (py - r).max(bounds[1]),
        (px + r).min(bounds[2]),
        (py + r).min(bounds[3]),
    ])
}

impl Gesture {
    pub fn point(at: [i32; 2]) -> Result<Self, Issue> {
        if !(1..1000).contains(&at[0]) || !(1..1000).contains(&at[1]) {
            return Err(Issue::InvalidPlan);
        }
        Ok(Self::Point(at))
    }

    pub fn drag(from: [i32; 2], to: [i32; 2]) -> Result<Self, Issue> {
        if !(1..1000).contains(&from[0])
            || !(1..1000).contains(&from[1])
            || !(1..1000).contains(&to[0])
            || !(1..1000).contains(&to[1])
            || from == to
        {
            return Err(Issue::InvalidPlan);
        }
        Ok(Self::Drag(from, to))
    }

    pub fn scroll(at: [i32; 2], dy: i32) -> Result<Self, Issue> {
        if !(1..1000).contains(&at[0])
            || !(1..1000).contains(&at[1])
            || dy == 0
            || !(-MAX_SCROLL..=MAX_SCROLL).contains(&dy)
        {
            return Err(Issue::InvalidPlan);
        }
        Ok(Self::Scroll(at, dy))
    }

    pub fn key(key: &str) -> Result<Self, Issue> {
        let name = SAFE_KEYS
            .iter()
            .copied()
            .find(|name| name.eq_ignore_ascii_case(key))
            .ok_or(Issue::InvalidPlan)?;
        Ok(Self::Key(name))
    }

    pub fn wire_op(&self) -> &'static str {
        match self {
            Self::Point(_) => "point",
            Self::Drag(_, _) | Self::Stroke(_) => "drag",
            Self::Scroll(_, _) => "scroll",
            Self::Key(_) => "press",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        let mut tokens = s.split_whitespace();
        let op = tokens.next()?;
        let args = tokens.collect::<Vec<_>>();
        match (op, args.as_slice()) {
            ("接管点击" | "point", [x, y]) => Some(Self::Point([x.parse().ok()?, y.parse().ok()?])),
            ("接管拖动" | "drag", [x, y, r, b]) => Some(Self::Drag(
                [x.parse().ok()?, y.parse().ok()?],
                [r.parse().ok()?, b.parse().ok()?],
            )),
            ("接管滚动" | "scroll", [x, y, dy]) => {
                let dy: i32 = dy.parse().ok()?;
                if dy == 0 || !(-MAX_SCROLL..=MAX_SCROLL).contains(&dy) {
                    return None;
                }
                Some(Self::Scroll([x.parse().ok()?, y.parse().ok()?], dy))
            }
            ("按键" | "press", [key]) => Self::key(key).ok(),
            _ => None,
        }
    }

    pub fn path(&self, bounds: [i32; 4]) -> Result<Vec<[i32; 2]>, Issue> {
        match *self {
            Self::Stroke(ref path) => {
                if !(3..=200).contains(&path.len()) {
                    return Err(Issue::InvalidPlan);
                }
                let mut out = vec![map_point(path[0], bounds)?];
                let mut length = 0;
                for &p in &path[1..] {
                    let [x, y] = *out.last().ok_or(Issue::InvalidPlan)?;
                    let [u, v] = map_point(p, bounds)?;
                    let d = (u - x).abs().max((v - y).abs());
                    if d == 0 {
                        continue;
                    }
                    length += d;
                    let steps = (d + 7) / 8;
                    if out.len() + steps as usize > 257 {
                        return Err(Issue::InvalidPlan);
                    }
                    out.extend((1..=steps).map(|i| [x + (u - x) * i / steps, y + (v - y) * i / steps]));
                }
                if length < 9 {
                    return Err(Issue::InvalidPlan);
                }
                Ok(out)
            }
            Self::Point(a) | Self::Scroll(a, _) => Ok(vec![map_point(a, bounds)?]),
            Self::Drag(a, b) => {
                let [x, y] = map_point(a, bounds)?;
                let [r, b] = map_point(b, bounds)?;
                let n = ((r - x).abs().max((b - y).abs()) + 7) / 8;
                if !(2..=256).contains(&n) {
                    return Err(Issue::InvalidPlan);
                }
                Ok((0..=n).map(|i| [x + (r - x) * i / n, y + (b - y) * i / n]).collect())
            }
            Self::Key(_) => Ok(vec![]),
        }
    }

    pub fn preview_box(&self, bounds: [i32; 4]) -> Result<Option<[i32; 4]>, Issue> {
        match *self {
            Self::Stroke(_) => {
                let path = self.path(bounds)?;
                let [x, y] = path[0];
                let mut rect = [x, y, x, y];
                for [u, v] in path {
                    rect = [rect[0].min(u), rect[1].min(v), rect[2].max(u), rect[3].max(v)];
                }
                Ok(Some([
                    (rect[0] - 10).max(bounds[0]),
                    (rect[1] - 10).max(bounds[1]),
                    (rect[2] + 10).min(bounds[2]),
                    (rect[3] + 10).min(bounds[3]),
                ]))
            }
            Self::Point(a) | Self::Scroll(a, _) => Ok(Some(guide_box(a, bounds)?)),
            Self::Drag(a, b) => {
                let [x1, y1] = map_point(a, bounds)?;
                let [x2, y2] = map_point(b, bounds)?;
                let pad = 10;
                Ok(Some([
                    (x1.min(x2) - pad).max(bounds[0]),
                    (y1.min(y2) - pad).max(bounds[1]),
                    (x1.max(x2) + pad).min(bounds[2]),
                    (y1.max(y2) + pad).min(bounds[3]),
                ]))
            }
            Self::Key(_) => Ok(None),
        }
    }

    pub fn events(&self, bounds: [i32; 4]) -> Result<Vec<PlannedEvent>, Issue> {
        use PlannedEvent::*;
        match *self {
            Self::Key(k) => Ok(vec![KeyDown { key: k.to_string() }, KeyUp { key: k.to_string() }]),
            Self::Scroll(at, dy) => {
                if dy == 0 || !(-MAX_SCROLL..=MAX_SCROLL).contains(&dy) {
                    return Err(Issue::InvalidPlan);
                }
                let [x, y] = map_point(at, bounds)?;
                Ok(vec![
                    MouseMove {
                        x: x.into(),
                        y: y.into(),
                    },
                    Scroll { dx: 0, dy: dy.into() },
                ])
            }
            Self::Point(_) => {
                let [x, y] = self.path(bounds)?[0];
                Ok(vec![
                    MouseMove {
                        x: x.into(),
                        y: y.into(),
                    },
                    MouseDown { button: Button::Left },
                    Sleep { ms: 20 },
                    MouseUp { button: Button::Left },
                ])
            }
            Self::Drag(_, _) | Self::Stroke(_) => {
                let pts = self.path(bounds)?;
                let stride = (pts.len() / 32).max(1);
                let mut out = Vec::with_capacity(pts.len() * 2 + 2);
                for (i, [x, y]) in pts.iter().copied().enumerate() {
                    out.push(MouseMove {
                        x: x.into(),
                        y: y.into(),
                    });
                    if i == 0 {
                        out.push(MouseDown { button: Button::Left });
                        out.push(Sleep { ms: 20 });
                    } else if i % stride == 0 {
                        out.push(Sleep { ms: 5 });
                    }
                }
                out.push(MouseUp { button: Button::Left });
                Ok(out)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn closed_stroke_uses_every_vertex_with_one_press_and_release() {
        let bounds = [-1100, 50, -100, 550];
        let path = vec![[100, 100], [310, 750], [600, 300], [100, 100]];
        let gesture = Gesture::Stroke(path.clone());
        let points = gesture.path(bounds).unwrap();
        assert_eq!(points.first(), points.last());
        for p in path {
            assert!(points.contains(&map_point(p, bounds).unwrap()));
        }
        assert!(
            points
                .windows(2)
                .all(|p| (p[0][0] - p[1][0]).abs() <= 8 && (p[0][1] - p[1][1]).abs() <= 8)
        );
        let events = gesture.events(bounds).unwrap();
        assert_eq!(
            events
                .iter()
                .filter(|e| matches!(e, PlannedEvent::MouseDown { .. }))
                .count(),
            1
        );
        assert_eq!(
            events
                .iter()
                .filter(|e| matches!(e, PlannedEvent::MouseUp { .. }))
                .count(),
            1
        );
        assert_eq!(gesture.preview_box(bounds).unwrap(), Some([-1010, 90, -490, 435]));
        for bad in [
            vec![[100, 100]; 3],
            vec![[500, 500], [1300, 100], [100, 100]],
            vec![[1, 1]; 201],
            vec![[1, 1], [999, 999], [1, 1], [999, 999]],
        ] {
            assert!(Gesture::Stroke(bad).events(bounds).is_err());
        }
    }
    #[test]
    fn bounded_drag_never_leaves_frame_and_releases() {
        let bounds = [-1100, 50, -100, 550];
        let g = Gesture::parse("接管拖动 100 100 900 900").unwrap();
        let points = g.path(bounds).unwrap();
        assert_eq!(points[0], [-1000, 100]);
        assert_eq!(points.last(), Some(&[-200, 500]));
        assert!(points.windows(2).all(|p| (p[0][0] - p[1][0]).abs() <= 8));
        let events = g.events(bounds).unwrap();
        assert!(matches!(events.last(), Some(PlannedEvent::MouseUp { .. })));
        assert_eq!(
            events
                .iter()
                .filter(|e| matches!(e, PlannedEvent::MouseDown { .. }))
                .count(),
            1
        );
        let preview = g.preview_box(bounds).unwrap().unwrap();
        assert!(preview[0] >= bounds[0] && preview[1] >= bounds[1]);
        assert!(preview[2] <= bounds[2] && preview[3] <= bounds[3]);
    }
    #[test]
    fn scroll_and_point_preview_stay_within_bounds() {
        let bounds = [100, 200, 900, 800];
        let g = Gesture::parse("接管滚动 500 500 -4").unwrap();
        let events = g.events(bounds).unwrap();
        assert_eq!(
            events,
            vec![
                PlannedEvent::MouseMove { x: 500.0, y: 500.0 },
                PlannedEvent::Scroll { dx: 0, dy: -4 }
            ]
        );
        let box_rect = guide_box([10, 10], bounds).unwrap();
        assert!(box_rect[0] >= bounds[0] && box_rect[1] >= bounds[1]);
        assert!(box_rect[2] <= bounds[2] && box_rect[3] <= bounds[3]);
        assert!(Gesture::parse("接管滚动 500 500 0").is_none());
        assert!(Gesture::parse("接管滚动 500 500 99").is_none());
    }
    #[test]
    fn reject_borders_extremes_and_unapproved_keys() {
        for s in [
            "press enter",
            "按键 ctrl+v",
            "press tab then click",
            "press delete",
            "press win",
        ] {
            assert!(Gesture::parse(s).is_none());
        }
        assert_eq!(
            Gesture::parse("按键 Tab")
                .unwrap()
                .events([0, 0, 600, 300])
                .unwrap()
                .len(),
            2
        );
        for s in [
            "point -1 50",
            "point 1000 200",
            "drag 30 60 30 60",
            "point 2147483647 4",
        ] {
            assert!(Gesture::parse(s).unwrap().events([0, 0, 600, 300]).is_err());
        }
    }
}
