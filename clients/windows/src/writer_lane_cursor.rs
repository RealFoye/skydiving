//! Paint-only assistant pointers. No physical pointer, keyboard, desktop
//! surface or accessible task text is involved.
use super::*;
use std::{cell::RefCell, collections::HashMap, sync::OnceLock};
use windows::Win32::Foundation::POINT;

const WIDTH: i32 = 148;
const HEIGHT: i32 = 46;
const KEY_COLOR: COLORREF = COLORREF(0x00ff00ff);
const WHITE: COLORREF = COLORREF(0x00ffffff);

#[derive(Clone, Copy)]
struct Placement {
    origin: [i32; 2],
    tip: [i32; 2],
    flip_x: bool,
    flip_y: bool,
}
impl Placement {
    fn new(frame: [i32; 4], control: [i32; 4]) -> Option<Self> {
        desktop::session::dimensions(frame).ok()?;
        let [l, t, r, b] = control;
        if l < frame[0] || t < frame[1] || r > frame[2] || b > frame[3] || r <= l || b <= t {
            return None;
        }
        let tip = [l + (r - l) / 2, t + (b - t) / 2];
        let axis = |a, n, z, length| {
            let flipped = n - px(2) + length > z;
            let start = if flipped { n + px(2) - length } else { n - px(2) };
            (start >= a && start + length <= z).then_some((start, flipped))
        };
        let (x, flip_x) = axis(frame[0], tip[0], frame[2], px(WIDTH))?;
        let (y, flip_y) = axis(frame[1], tip[1], frame[3], px(HEIGHT))?;
        Some(Self {
            origin: [x, y],
            tip,
            flip_x,
            flip_y,
        })
    }

    // Approach the center from inside the same frame. Settle before an
    // approval becomes available. Never animate across other windows.
    fn position(self, frame: [i32; 4], ms: u128) -> [i32; 2] {
        let left = 160 - ms.min(160) as i32;
        let approach = |pos: i32, min: i32, max: i32, n: i32| {
            let delta = if max - pos >= pos - min {
                (max - pos).min(n)
            } else {
                -(pos - min).min(n)
            };
            pos + delta * left * left / (160 * 160)
        };
        [
            approach(self.origin[0], frame[0], frame[2] - px(WIDTH), px(22)),
            approach(self.origin[1], frame[1], frame[3] - px(HEIGHT), px(12)),
        ]
    }

    fn point(self, x: i32, y: i32) -> POINT {
        POINT {
            x: px(if self.flip_x { WIDTH - x } else { x }),
            y: px(if self.flip_y { HEIGHT - y } else { y }),
        }
    }
}

#[derive(Clone)]
struct Badge {
    placement: Placement,
    color: COLORREF,
    text: String,
}
thread_local! {
    static BADGES: RefCell<HashMap<isize,Badge>> = RefCell::new(HashMap::new());
}

extern "system" fn pointer_proc(h: HWND, message: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    // SAFETY: the window procedure only handles this UI thread's owned
    // overlays. Copy the paint state before calling re-entrant Win32 APIs.
    unsafe {
        match message {
            WM_MOUSEACTIVATE => LRESULT(MA_NOACTIVATE as isize),
            WM_NCHITTEST => LRESULT(HTTRANSPARENT as isize),
            WM_ERASEBKGND => LRESULT(1),
            WM_PAINT => {
                let mut ps = PAINTSTRUCT::default();
                let dc = BeginPaint(h, &mut ps);
                if let Some(badge) = BADGES.with(|m| m.borrow().get(&(h.0 as isize)).cloned()) {
                    badge.paint(dc);
                }
                let _ = EndPaint(h, &ps);
                LRESULT(0)
            }
            _ => DefWindowProcW(h, message, wp, lp),
        }
    }
}

impl Badge {
    fn paint(&self, dc: HDC) {
        let place = self.placement;
        let mut text: Vec<_> = self.text.encode_utf16().collect();
        // SAFETY: the DC is valid for this paint. Restore all original GDI
        // objects before deleting the brushes, font and outline we created.
        unsafe {
            let key = CreateSolidBrush(KEY_COLOR);
            FillRect(
                dc,
                &RECT {
                    left: 0,
                    top: 0,
                    right: px(WIDTH),
                    bottom: px(HEIGHT),
                },
                key,
            );
            let _ = DeleteObject(key.into());
            let ink = CreateSolidBrush(self.color);
            let outline = CreatePen(PS_SOLID, px(2), WHITE);
            let old_ink = SelectObject(dc, ink.into());
            let old_pen = SelectObject(dc, outline.into());
            let a = place.point(21, 13);
            let b = place.point(WIDTH - 2, HEIGHT - 2);
            let mut bounds = RECT {
                left: a.x.min(b.x),
                right: a.x.max(b.x),
                top: a.y.min(b.y),
                bottom: a.y.max(b.y),
            };
            let _ = RoundRect(dc, bounds.left, bounds.top, bounds.right, bounds.bottom, px(24), px(24));
            let arrow =
                [(2, 2), (3, 28), (9, 22), (15, 34), (21, 31), (15, 20), (26, 19)].map(|(x, y)| place.point(x, y));
            let _ = Polygon(dc, &arrow);
            SelectObject(dc, old_ink);
            SelectObject(dc, old_pen);
            let _ = DeleteObject(ink.into());
            let _ = DeleteObject(outline.into());
            let font = CreateFontW(
                -px(14),
                0,
                0,
                0,
                600,
                0,
                0,
                0,
                DEFAULT_CHARSET,
                OUT_DEFAULT_PRECIS,
                CLIP_DEFAULT_PRECIS,
                ANTIALIASED_QUALITY,
                0,
                w!("Segoe UI"),
            );
            let old = SelectObject(dc, font.into());
            let _ = SetBkMode(dc, TRANSPARENT);
            let _ = SetTextColor(dc, WHITE);
            bounds.left += px(10);
            bounds.right -= px(10);
            DrawTextW(
                dc,
                &mut text,
                &mut bounds,
                DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS | DT_NOPREFIX,
            );
            SelectObject(dc, old);
            let _ = DeleteObject(font.into());
        }
    }
}

pub(super) struct Pointer {
    h: HWND,
    frame: [i32; 4],
    placement: Placement,
    since: Instant,
    excluded: bool,
    shown: Option<[i32; 2]>,
}

impl Pointer {
    /// Create hidden. In particular, a failed capture exclusion must not
    /// cause even a single visible frame.
    fn hidden(t: &Target, id: u8, frame: [i32; 4], control: [i32; 4]) -> Option<Self> {
        let placement = Placement::new(frame, control)?;
        let color = *COLORS.get(id.checked_sub(1)? as usize)?;
        let app = t.image.chars().take(80).collect::<String>();
        let badge = Badge {
            placement,
            color,
            text: format!("#{id} · {app}"),
        };
        // SAFETY: the class contains no app state pointers. This window is
        // created, painted, hidden and destroyed only from its owning thread.
        unsafe {
            let instance = GetModuleHandleW(None).ok()?;
            let class = w!("Skydiving.LanePointer");
            static REGISTERED: OnceLock<bool> = OnceLock::new();
            if !REGISTERED.get_or_init(|| {
                RegisterClassW(&WNDCLASSW {
                    hInstance: instance.into(),
                    lpszClassName: class,
                    lpfnWndProc: Some(pointer_proc),
                    ..Default::default()
                }) != 0
            }) {
                return None;
            }
            let h = CreateWindowExW(
                WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST,
                class,
                w!("Skydiving"),
                WS_POPUP,
                placement.origin[0],
                placement.origin[1],
                px(WIDTH),
                px(HEIGHT),
                None,
                None,
                Some(instance.into()),
                None,
            )
            .ok()?;
            let excluded = SetWindowDisplayAffinity(h, WDA_EXCLUDEFROMCAPTURE).is_ok();
            BADGES.with(|m| m.borrow_mut().insert(h.0 as isize, badge));
            Some(Self {
                h,
                frame,
                placement,
                since: Instant::now(),
                excluded,
                shown: None,
            })
        }
    }

    pub(super) fn at(t: &Target, id: u8, frame: [i32; 4], control: [i32; 4]) -> Option<Self> {
        let mut pointer = Self::hidden(t, id, frame, control)?;
        pointer.tick(t).then_some(pointer)
    }

    pub(super) fn tick(&mut self, t: &Target) -> bool {
        const END: u128 = 2200;
        let ms = self.since.elapsed().as_millis();
        if !self.excluded || ms >= END {
            return false;
        }
        let raw = probe::raw_window(probe::hwnd(t.window));
        if raw.bounds != self.frame || raw.iconic || raw.pid != t.pid || !raw.visible || raw.cloaked {
            return false;
        }
        let [x, y] = self.placement.position(self.frame, ms);
        let [tip_x, tip_y] = self.placement.tip;
        // SAFETY: only this top-level overlay is positioned. If another
        // window covers the action point, suppress the cue entirely.
        unsafe {
            let right = x + px(WIDTH) - 1;
            let bottom = y + px(HEIGHT) - 1;
            for (x, y) in [(tip_x, tip_y), (x, y), (right, y), (right, bottom), (x, bottom)] {
                let hit = WindowFromPoint(POINT { x, y });
                if hit != self.h && GetAncestor(hit, GA_ROOT) != probe::hwnd(t.window) {
                    return false;
                }
            }
            let alpha = (255 * ms.min(120) / 120).min(255 * (END - ms).min(280) / 280) as u8;
            if SetLayeredWindowAttributes(self.h, KEY_COLOR, alpha, LWA_ALPHA | LWA_COLORKEY).is_err() {
                return false;
            }
            if self.shown != Some([x, y]) {
                if SetWindowPos(
                    self.h,
                    Some(HWND_TOPMOST),
                    x,
                    y,
                    0,
                    0,
                    SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW,
                )
                .is_err()
                {
                    return false;
                }
                self.shown = Some([x, y]);
            }
        }
        true
    }
}

impl Drop for Pointer {
    fn drop(&mut self) {
        // SAFETY: this object owns exactly one UI-thread window.
        unsafe {
            let _ = ShowWindow(self.h, SW_HIDE);
            let _ = DestroyWindow(self.h);
        }
        BADGES.with(|m| m.borrow_mut().remove(&(self.h.0 as isize)));
    }
}

/// Exercise only hidden, process-owned windows and private GDI memory.
/// Never call tick(), show a window, read screen pixels or target an app.
pub(super) fn offline_check(t: &Target) -> Result<(), ()> {
    let frame = [-px(800), -px(600), px(800), px(600)];
    let small = [-40, -12, 40, 12];
    let edge = [px(773), px(564), px(799), px(599)];
    let lower = Placement::new(frame, edge).ok_or(())?;
    if !lower.flip_x
        || !lower.flip_y
        || lower.position(frame, 0) == lower.origin
        || lower.position(frame, 160) != lower.origin
        || lower.position(frame, 2500) != lower.origin
        || Placement::new(frame, [0, 0, 100000, 20]).is_some()
        || Placement::new([0, 0, 40, 40], [1, 1, 30, 30]).is_some()
        || Placement::new(frame, [0, 0, 0, 0]).is_some()
    {
        return Err(());
    }
    for (i, color) in COLORS.into_iter().enumerate() {
        let id = i as u8 + 1;
        let pointer = Pointer::hidden(t, id, frame, small).ok_or(())?;
        let h = pointer.h;
        let badge = BADGES.with(|m| m.borrow().get(&(h.0 as isize)).cloned()).ok_or(())?;
        if badge.text != format!("#{id} · {}", t.image) || badge.color != color || badge.placement.tip != [0, 0] {
            return Err(());
        }
        // SAFETY: h and the private paint DC belong to this test thread.
        unsafe {
            let style = GetWindowLongPtrW(h, GWL_EXSTYLE) as u32;
            let required = (WS_EX_LAYERED | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_TOPMOST).0;
            if style & required != required
                || IsWindowVisible(h).as_bool()
                || text(h) != "Skydiving"
                || SendMessageW(h, WM_NCHITTEST, None, None) != LRESULT(HTTRANSPARENT as isize)
                || SendMessageW(h, WM_MOUSEACTIVATE, None, None) != LRESULT(MA_NOACTIVATE as isize)
            {
                return Err(());
            }
            let dc = CreateCompatibleDC(None);
            let bitmap = CreateBitmap(px(WIDTH), px(HEIGHT), 1, 32, None);
            let original = SelectObject(dc, bitmap.into());
            badge.paint(dc);
            let arrow = GetPixel(dc, px(6), px(13));
            let corner = GetPixel(dc, 0, px(42));
            SelectObject(dc, original);
            let _ = DeleteObject(bitmap.into());
            let _ = DeleteDC(dc);
            if arrow != color || corner != KEY_COLOR {
                return Err(());
            }
        }
        drop(pointer);
        if BADGES.with(|m| m.borrow().contains_key(&(h.0 as isize))) {
            return Err(());
        }
    }
    Ok(())
}
