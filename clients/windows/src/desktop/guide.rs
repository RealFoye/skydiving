//! Physical desktop pixels. Every rectangle is half open, like UIA and Win32.
//! These placements are paint-only. They never become an Action or a Gesture.
use super::session::dimensions;

pub type Bounds = [i32; 4];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Box,
    Circle,
    Arrow,
    Step(u8),
    Card { height: i32 },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Side {
    Below,
    Above,
    Right,
    Left,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Plan {
    pub frame: Bounds,
    pub anchor: Bounds,
    pub area: Bounds,
    pub kind: Kind,
    pub side: Side,
    pub dpi: u32,
}

pub fn scale(n: i32, dpi: u32) -> i32 {
    ((i64::from(n) * i64::from(dpi) + 48) / 96) as i32
}

pub fn valid_anchor(frame: Bounds, anchor: Bounds) -> bool {
    dimensions(frame).is_ok() && inside(anchor, frame)
}

fn inside([l, t, r, b]: Bounds, [x, y, right, bottom]: Bounds) -> bool {
    l >= x && t >= y && r <= right && b <= bottom && l < r && t < b
}

pub fn intersects([l, t, r, b]: Bounds, [x, y, right, bottom]: Bounds) -> bool {
    l < right && r > x && t < bottom && b > y
}

/// Project the center of a pixel in the actual published image. Do not
/// round-trip through the coarser 0..1000 gesture coordinate space.
pub fn pixel(frame: Bounds, size: [u32; 2], at: [i64; 2], dpi: u32) -> Option<Bounds> {
    let span = dimensions(frame).ok()?;
    if !(96..=480).contains(&dpi) {
        return None;
    }
    let axis = |k: usize| {
        if !(1..=16384).contains(&size[k]) || !(0..i64::from(size[k])).contains(&at[k]) {
            return None;
        }
        let pos = (2 * at[k] + 1) * i64::from(span[k]) / (2 * i64::from(size[k]));
        let width = scale(28, dpi).min(span[k] as i32);
        let left = frame[k] + (pos as i32 - width / 2).clamp(0, span[k] as i32 - width);
        Some((left, left + width))
    };
    let (l, r) = axis(0)?;
    let (t, b) = axis(1)?;
    Some([l, t, r, b])
}

pub const CARD_WIDTH: i32 = 288;

impl Plan {
    pub fn new(frame: Bounds, anchor: Bounds, kind: Kind, dpi: u32) -> Option<Self> {
        Self::arrange(frame, anchor, kind, dpi, &[])
    }

    pub fn arrange(frame: Bounds, anchor: Bounds, kind: Kind, dpi: u32, existing: &[Self]) -> Option<Self> {
        if !(96..=480).contains(&dpi) || !valid_anchor(frame, anchor) {
            return None;
        }
        let px = |n| scale(n, dpi);
        let [x, y, right, bottom] = frame;
        let [l, t, r, b] = anchor;
        let free = |area| {
            existing.iter().all(|prior| {
                prior.frame == frame
                    && prior.dpi == dpi
                    && !intersects(area, prior.area)
                    && (prior.anchor == anchor || (!intersects(area, prior.anchor) && !intersects(anchor, prior.area)))
            })
        };
        let base = Self {
            frame,
            anchor,
            area: anchor,
            kind,
            side: Side::Below,
            dpi,
        };
        let (w, h) = match kind {
            Kind::Box | Kind::Circle => {
                return ((r - l).min(b - t) >= px(9) && (r - l) * (b - t) <= 4_194_304 && free(anchor)).then_some(base);
            }
            Kind::Step(1..=99) => (px(34), px(34)),
            Kind::Step(_) => return None,
            Kind::Arrow => (px(44), px(44)),
            Kind::Card { height } if (px(44)..=px(200)).contains(&height) => (px(CARD_WIDTH), height),
            Kind::Card { .. } => return None,
        };
        if w > right - x || h > bottom - y {
            return None;
        }
        let cx = (l + (r - l) / 2 - w / 2).clamp(x, right - w);
        let cy = (t + (b - t) / 2 - h / 2).clamp(y, bottom - h);
        let gap = px(5);
        for (side, left, top) in [
            (Side::Below, cx, b + gap),
            (Side::Above, cx, t - gap - h),
            (Side::Right, r + gap, cy),
            (Side::Left, l - gap - w, cy),
        ] {
            let area = [left, top, left + w, top + h];
            if !inside(area, frame) || intersects(area, anchor) || !free(area) {
                continue;
            }
            // A clamped arrow must still point at its own control.
            if kind == Kind::Arrow
                && match side {
                    Side::Above | Side::Below => !(l..r).contains(&(left + w / 2)),
                    Side::Left | Side::Right => !(t..b).contains(&(top + h / 2)),
                }
            {
                continue;
            }
            return Some(Self { area, side, ..base });
        }
        None
    }

    /// Include the anchor and the gap to its annotation, not just four
    /// sampled corners of the overlay. A one-pixel obstruction is enough.
    pub fn blocked(&self, other: Bounds) -> bool {
        let [l, t, r, b] = self.anchor;
        let [x, y, right, bottom] = self.area;
        intersects([l.min(x), t.min(y), r.max(right), b.max(bottom)], other)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const FRAME: Bounds = [-1600, -200, -800, 400];
    const A: Bounds = [-1550, -120, -1450, -80];

    #[test]
    fn anchor_cannot_escape_any_edge_or_overflow() {
        for bad in [
            [-1601, 0, -1500, 20],
            [-1100, -201, -900, 0],
            [-900, 0, -799, 50],
            [-950, 20, -900, 401],
            [-900, 0, -910, 20],
            [-900, 22, -880, 22],
            [i32::MIN, 0, i32::MAX, 50],
        ] {
            assert!(Plan::new(FRAME, bad, Kind::Box, 96).is_none());
        }
        for bad in [0, 48, 481, u32::MAX] {
            assert!(Plan::new(FRAME, A, Kind::Circle, bad).is_none());
        }
        assert!(Plan::new([0, 0, 16000, 16000], [0, 0, 16000, 16000], Kind::Box, 96).is_none());
        assert!(Plan::new([i32::MIN, 0, i32::MAX, 30], A, Kind::Box, 96).is_none());
        assert!(Plan::new(FRAME, A, Kind::Step(100), 96).is_none());
        assert!(Plan::new(FRAME, A, Kind::Step(0), 96).is_none());
    }

    #[test]
    fn high_dpi_moves_badges_above_or_hides_them_without_covering_anchor() {
        let edge = [-900, 350, -800, 400];
        for dpi in [96, 120, 144, 192, 240] {
            for kind in [Kind::Step(99), Kind::Arrow, Kind::Card { height: scale(76, dpi) }] {
                let plan = Plan::new(FRAME, edge, kind, dpi).unwrap();
                assert!(inside(plan.area, FRAME));
                assert!(!intersects(plan.area, edge));
                assert_eq!(plan.side, Side::Above);
            }
        }
        assert!(Plan::new(FRAME, FRAME, Kind::Step(2), 96).is_none());
        assert!(Plan::new(FRAME, A, Kind::Card { height: 1000 }, 96).is_none());
        assert!(Plan::new(FRAME, [-1600, -200, -1594, -194], Kind::Arrow, 96).is_none());
        for k in [Kind::Box, Kind::Circle] {
            assert_eq!(Plan::new(FRAME, A, k, 144).unwrap().area, A);
        }
    }

    #[test]
    fn matching_annotations_choose_distinct_spaces_without_obscuring_targets() {
        let anchor = [-1250, 70, -1150, 130];
        let mut placed = Vec::new();
        for kind in [Kind::Box, Kind::Arrow, Kind::Step(3), Kind::Card { height: 80 }] {
            let item = Plan::arrange(FRAME, anchor, kind, 96, &placed).unwrap();
            assert!(placed.iter().all(|p| !intersects(p.area, item.area)));
            placed.push(item);
        }
        assert!(Plan::arrange(FRAME, anchor, Kind::Circle, 96, &placed).is_none());
        assert!(Plan::arrange(FRAME, anchor, Kind::Arrow, 144, &placed).is_none());
        assert!(Plan::arrange(FRAME, placed[2].area, Kind::Box, 96, &placed).is_none());
    }

    #[test]
    fn blocker_can_be_in_the_middle_on_a_single_edge_or_in_the_gap() {
        let p = Plan::new(FRAME, A, Kind::Arrow, 96).unwrap();
        assert!(p.blocked([-1501, -101, -1500, -100]));
        assert!(p.blocked([-1551, -90, -1549, -89]));
        assert!(p.blocked([-1500, -79, -1499, -78]));
        assert!(p.blocked([-1500, -70, -1499, -69]));
        assert!(!p.blocked([-1640, -111, -1550, -100]));
    }

    #[test]
    fn pixels_map_exactly_on_scaled_frames_even_at_negative_origins() {
        let map = |at| pixel(FRAME, [400, 300], at, 144);
        assert_eq!(map([0, 0]), Some([-1600, -200, -1558, -158]));
        assert_eq!(map([399, 299]), Some([-842, 358, -800, 400]));
        assert_eq!(map([200, 150]), Some([-1220, 80, -1178, 122]));
        for at in [[400, 299], [399, 300], [0, -1], [i64::MAX, 1], [i64::MIN, 0]] {
            assert!(map(at).is_none());
        }
        for size in [[0, 100], [100, 0], [16385, 30], [u32::MAX, 120]] {
            assert!(pixel(FRAME, size, [0, 0], 96).is_none());
        }
        assert!(pixel(FRAME, [10, 10], [0, 0], 0).is_none());
    }
}
