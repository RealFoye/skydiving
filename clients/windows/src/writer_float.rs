//! A separate, non-activating tool window. It never examines what is under it.
use super::*;
const WIDTH: i32 = 276;
const HEIGHT: i32 = 62;
pub(super) const FLOAT_ACTION: usize = 140;
pub(super) const FLOAT_OPEN: usize = 141;
pub(super) const FLOAT_TALK: usize = 142;

pub(super) struct Floating(HWND);
impl Floating {
    pub(super) fn new(main: HWND) -> windows::core::Result<Self> {
        // SAFETY: only UI-thread windows. Store the owner's opaque HWND as a
        // scalar, never a pointer to the Rust window or its movable fields.
        unsafe {
            let instance = GetModuleHandleW(None)?;
            let class = w!("Skydiving.Float");
            let wc = WNDCLASSW {
                hInstance: instance.into(),
                lpszClassName: class,
                lpfnWndProc: Some(float_proc),
                hCursor: LoadCursorW(None, IDC_HAND)?,
                style: CS_DROPSHADOW,
                ..Default::default()
            };
            if RegisterClassW(&wc) == 0 {
                return Err(windows::core::Error::from_thread());
            }
            let h = CreateWindowExW(
                WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE,
                class,
                w!("Skydiving"),
                WS_POPUP,
                0,
                0,
                px(WIDTH),
                px(HEIGHT),
                None,
                None,
                Some(instance.into()),
                None,
            )?;
            SetWindowLongPtrW(h, GWLP_USERDATA, main.0 as isize);
            let rgn = CreateRoundRectRgn(0, 0, px(WIDTH) + 1, px(HEIGHT) + 1, px(32), px(32));
            if !rgn.0.is_null() && SetWindowRgn(h, Some(rgn), false) == 0 {
                let _ = DeleteObject(rgn.into());
            }
            let this = Self(h);
            this.place(true);
            Ok(this)
        }
    }
    fn place(&self, initial: bool) {
        // Clamp to the nearest work area on show, also after unplugging a display.
        unsafe {
            let mon = MonitorFromWindow(self.0, MONITOR_DEFAULTTONEAREST);
            let mut info = MONITORINFO {
                cbSize: size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            let mut old = RECT::default();
            if !GetMonitorInfoW(mon, &mut info).as_bool() || GetWindowRect(self.0, &mut old).is_err() {
                return;
            }
            let r = info.rcWork;
            let right = (r.right - px(WIDTH)).max(r.left);
            let bottom = (r.bottom - px(HEIGHT)).max(r.top);
            let x = if initial { right - px(24) } else { old.left };
            let y = if initial { bottom - px(124) } else { old.top };
            let _ = SetWindowPos(
                self.0,
                Some(HWND_TOPMOST),
                x.clamp(r.left, right),
                y.clamp(r.top, bottom),
                0,
                0,
                SWP_NOSIZE | SWP_NOACTIVATE,
            );
        }
    }
    pub(super) fn show(&self, show: bool) {
        if show {
            self.place(false);
        }
        unsafe {
            let _ = ShowWindow(self.0, if show { SW_SHOWNOACTIVATE } else { SW_HIDE });
        }
    }
    pub(super) fn update(&self, detail: &str, busy: bool) {
        let button = if busy {
            tr("停止", "Stop")
        } else {
            tr("打开", "Open")
        };
        let title = format!("Skydiving\n{detail}\n{button}");
        if text(self.0) != title {
            set(self.0, &title);
            unsafe {
                let _ = InvalidateRect(Some(self.0), None, false);
            }
        }
    }
    pub(super) fn handle(&self) -> HWND {
        self.0
    }
    pub(super) fn title(&self) -> String {
        text(self.0)
    }
}
impl Drop for Floating {
    fn drop(&mut self) {
        unsafe {
            let _ = DestroyWindow(self.0);
            if let Ok(instance) = GetModuleHandleW(None) {
                let _ = UnregisterClassW(w!("Skydiving.Float"), Some(instance.into()));
            }
        }
    }
}

extern "system" fn float_proc(h: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    // SAFETY: no dereferencing user data, just posting ids to the editor.
    unsafe {
        let main = HWND(GetWindowLongPtrW(h, GWLP_USERDATA) as *mut _);
        match msg {
            WM_NCHITTEST => {
                let mut r = RECT::default();
                let _ = GetWindowRect(h, &mut r);
                let x = lp.0 as i16 as i32 - r.left;
                return LRESULT(if x < px(32) { HTCAPTION } else { HTCLIENT } as isize);
            }
            WM_LBUTTONDOWN => {
                let x = lp.0 as i16 as i32;
                if (px(161)..px(WIDTH - 72)).contains(&x) && !main.0.is_null() {
                    let _ = PostMessageW(Some(main), ACTION, WPARAM(FLOAT_TALK), LPARAM(0));
                }
            }
            WM_LBUTTONUP => {
                let x = lp.0 as i16 as i32;
                if (px(161)..px(WIDTH - 72)).contains(&x) {
                    return LRESULT(0);
                }
                let target = if x >= px(WIDTH - 72) { FLOAT_ACTION } else { FLOAT_OPEN };
                if !main.0.is_null() {
                    let _ = PostMessageW(Some(main), ACTION, WPARAM(target), LPARAM(0));
                }
            }
            WM_CLOSE => {
                if !main.0.is_null() {
                    let _ = PostMessageW(Some(main), EXIT, WPARAM(0), LPARAM(0));
                }
            }
            WM_DISPLAYCHANGE | WM_SETTINGCHANGE => {
                if !main.0.is_null() {
                    let _ = PostMessageW(Some(main), RESIZE, WPARAM(0), LPARAM(0));
                }
            }
            WM_PAINT => paint(h),
            _ => return DefWindowProcW(h, msg, wp, lp),
        }
    }
    LRESULT(0)
}

fn paint(h: HWND) {
    let title = text(h);
    let mut labels = title.lines();
    let brand = labels.next().unwrap_or("Skydiving");
    let detail = labels.next().unwrap_or("");
    let action = labels.next().unwrap_or("");
    let rect = |x, y, r, b| RECT {
        left: px(x),
        top: px(y),
        right: px(r),
        bottom: px(b),
    };
    // SAFETY: DC and selected objects live through painting only. Restore
    // the previous font before releasing each temporary font.
    unsafe {
        let mut ps = PAINTSTRUCT::default();
        let dc = BeginPaint(h, &mut ps);
        let bg = CreateSolidBrush(TEAL);
        FillRect(dc, &rect(0, 0, WIDTH, HEIGHT), bg);
        let _ = DeleteObject(bg.into());
        let mint = COLORREF(0x00b1e8d8);
        let grip = CreateSolidBrush(mint);
        for x in [13, 19] {
            for y in [23, 30, 37] {
                FillRect(dc, &rect(x, y, x + 3, y + 3), grip);
            }
        }
        let _ = DeleteObject(grip.into());
        let _ = SetBkMode(dc, TRANSPARENT);
        let text_line =
            |value: &str, height: i32, weight: i32, color: COLORREF, mut r: RECT, format: DRAW_TEXT_FORMAT| {
                let font = CreateFontW(
                    -px(height),
                    0,
                    0,
                    0,
                    weight,
                    0,
                    0,
                    0,
                    DEFAULT_CHARSET,
                    OUT_DEFAULT_PRECIS,
                    CLIP_DEFAULT_PRECIS,
                    CLEARTYPE_QUALITY,
                    0,
                    if tr("zh", "en") == "zh" {
                        w!("Microsoft YaHei UI")
                    } else {
                        w!("Segoe UI")
                    },
                );
                let old = SelectObject(dc, font.into());
                let _ = SetTextColor(dc, color);
                let mut str16: Vec<u16> = value.encode_utf16().collect();
                if !str16.is_empty() {
                    DrawTextW(
                        dc,
                        &mut str16,
                        &mut r,
                        format | DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX,
                    );
                }
                let _ = SelectObject(dc, old);
                let _ = DeleteObject(font.into());
            };
        text_line(brand, 17, 700, PAPER, rect(34, 5, 160, 32), DT_LEFT);
        text_line(detail, 12, 400, mint, rect(34, 31, 160, 54), DT_LEFT);
        let mic = CreateSolidBrush(PAPER);
        let capsule = CreateRoundRectRgn(px(179), px(10), px(187), px(24), px(8), px(8));
        let _ = FillRgn(dc, capsule, mic);
        let _ = DeleteObject(capsule.into());
        let pen = CreatePen(PS_SOLID, px(2), PAPER);
        let old_pen = SelectObject(dc, pen.into());
        let _ =
            windows::Win32::Graphics::Gdi::Arc(dc, px(176), px(15), px(191), px(28), px(175), px(20), px(192), px(20));
        let _ = SelectObject(dc, old_pen);
        let _ = DeleteObject(pen.into());
        FillRect(dc, &rect(182, 27, 184, 31), mic);
        FillRect(dc, &rect(178, 30, 188, 32), mic);
        let _ = DeleteObject(mic.into());
        text_line(tr("按住", "Hold"), 12, 600, PAPER, rect(161, 33, 204, 55), DT_CENTER);
        let pill = CreateRoundRectRgn(px(207), px(13), px(264), px(50), px(24), px(24));
        let paper = CreateSolidBrush(PAPER);
        let _ = FillRgn(dc, pill, paper);
        let _ = DeleteObject(pill.into());
        let _ = DeleteObject(paper.into());
        text_line(action, 14, 600, TEAL, rect(207, 13, 264, 50), DT_CENTER);
        let _ = EndPaint(h, &ps);
    }
}
