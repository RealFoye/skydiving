//! Paint-only speech captions. The window title and accessibility controls
//! never contain an interim result. Only an explicit edit opens the writer.
use super::*;
use freefall_windows::speech::Stage;
use std::cell::RefCell;
use windows::Win32::Foundation::SIZE;

const WIDTH: i32 = 276;
const HEIGHT: i32 = 104;
pub(super) const CANCEL: usize = 143;
pub(super) const EDIT: usize = 144;

struct Display {
    ticket: isize,
    stage: Stage,
    words: String,
    reply: bool,
    automatic: bool,
    painted: Option<Instant>,
    interrupted: Option<usize>,
}

thread_local! {
    // The window procedure can re-enter the editor. Never borrow the Window
    // struct, or put pointers to movable Rust state in GWLP_USERDATA.
    static DISPLAY: RefCell<Option<Display>> = const { RefCell::new(None) };
}

pub(super) struct Caption {
    h: HWND,
    protected: bool,
    ticket: isize,
}

impl Caption {
    pub(super) fn new(main: HWND) -> windows::core::Result<Self> {
        unsafe {
            let instance = GetModuleHandleW(None)?;
            let class = w!("Skydiving.Caption");
            let wc = WNDCLASSW {
                hInstance: instance.into(),
                lpszClassName: class,
                lpfnWndProc: Some(caption_proc),
                hCursor: LoadCursorW(None, IDC_ARROW)?,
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
            let protected = SetWindowDisplayAffinity(h, WDA_EXCLUDEFROMCAPTURE).is_ok();
            let r = CreateRoundRectRgn(0, 0, px(WIDTH) + 1, px(HEIGHT) + 1, px(22), px(22));
            if !r.0.is_null() && SetWindowRgn(h, Some(r), false) == 0 {
                let _ = DeleteObject(r.into());
            }
            Ok(Self {
                h,
                protected,
                ticket: 0,
            })
        }
    }

    pub(super) fn begin(&mut self) {
        self.begin_for(false);
    }

    pub(super) fn begin_for(&mut self, reply: bool) {
        self.ticket = self.ticket.wrapping_add(1).max(1);
        DISPLAY.with(|d| {
            *d.borrow_mut() = Some(Display {
                ticket: self.ticket,
                stage: Stage::Opening,
                words: String::new(),
                reply,
                automatic: false,
                painted: None,
                interrupted: None,
            })
        });
    }

    pub(super) fn review_reply(&self, words: String, automatic: bool) {
        DISPLAY.with(|d| {
            if let Some(s) = d.borrow_mut().as_mut() {
                s.automatic = automatic && s.reply;
                s.painted = None;
            }
        });
        self.update(Stage::Review, Some(words));
    }

    /// Timer expiry alone is insufficient. Require the complete, current
    /// final to have been painted in our protected preview for the full delay.
    pub(super) fn reply_elapsed(&self, expected: Option<&str>) -> Option<Duration> {
        if !self.protected || !unsafe { IsWindowVisible(self.h).as_bool() } {
            return None;
        }
        DISPLAY.with(|d| {
            let current = d.borrow();
            let s = current.as_ref()?;
            if !s.reply
                || !s.automatic
                || s.ticket != self.ticket
                || s.stage != Stage::Review
                || s.interrupted.is_some()
                || expected.is_some_and(|text| text != s.words)
            {
                return None;
            }
            Some(s.painted?.elapsed())
        })
    }

    pub(super) fn reply_interrupt(&self) -> Option<(usize, isize)> {
        DISPLAY.with(|d| {
            let current = d.borrow();
            let s = current.as_ref()?;
            Some((s.interrupted?, s.ticket))
        })
    }

    pub(super) fn current(&self, ticket: isize) -> bool {
        self.ticket == ticket && ticket != 0 && DISPLAY.with(|d| d.borrow().is_some())
    }

    pub(super) fn update(&self, stage: Stage, words: Option<String>) {
        DISPLAY.with(|d| {
            if let Some(s) = d.borrow_mut().as_mut() {
                s.stage = stage;
                if let Some(words) = words {
                    s.words = words;
                }
            }
        });
        unsafe {
            let _ = InvalidateRect(Some(self.h), None, false);
        }
    }

    pub(super) fn attach(&self, anchor: HWND) {
        unsafe {
            if !self.protected || !IsWindowVisible(anchor).as_bool() || !self.current(self.ticket) {
                let _ = ShowWindow(self.h, SW_HIDE);
                return;
            }
            let mut a = RECT::default();
            let mut info = MONITORINFO {
                cbSize: size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            if GetWindowRect(anchor, &mut a).is_err()
                || !GetMonitorInfoW(MonitorFromWindow(anchor, MONITOR_DEFAULTTONEAREST), &mut info).as_bool()
            {
                let _ = ShowWindow(self.h, SW_HIDE);
                return;
            }
            let (x, y) = origin(a, info.rcWork);
            let mut old = RECT::default();
            if !IsWindowVisible(self.h).as_bool()
                || GetWindowRect(self.h, &mut old).is_err()
                || (old.left, old.top) != (x, y)
            {
                let _ = SetWindowPos(
                    self.h,
                    Some(HWND_TOPMOST),
                    x,
                    y,
                    0,
                    0,
                    SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW,
                );
            }
        }
    }

    pub(super) fn clear(&self) {
        DISPLAY.with(|d| d.borrow_mut().take());
        unsafe {
            let _ = ShowWindow(self.h, SW_HIDE);
        }
    }

    /// Exercise the real painter in a compatible memory DC. No screen pixels,
    /// focus change, external input, desktop search or actual recording.
    pub(super) fn offline_check(&mut self) -> Result<(), ()> {
        self.begin();
        let ticket = self.ticket;
        let long = "明天开会 Meeting 🌱 ".repeat(48) + "终稿";
        self.update(Stage::Listening, Some(long));
        unsafe {
            let style = WINDOW_EX_STYLE(GetWindowLongPtrW(self.h, GWL_EXSTYLE) as u32);
            if !style.contains(WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TOPMOST)
                || IsWindowVisible(self.h).as_bool()
                || text(self.h) != "Skydiving"
            {
                return Err(());
            }
            let dc = CreateCompatibleDC(None);
            if dc.0.is_null() {
                return Err(());
            }
            let bitmap = CreateBitmap(px(WIDTH), px(HEIGHT), 1, 32, None);
            if bitmap.0.is_null() {
                let _ = DeleteDC(dc);
                return Err(());
            }
            let old = SelectObject(dc, bitmap.into());
            let result = paint(dc);
            let _ = SelectObject(dc, old);
            let _ = DeleteObject(bitmap.into());
            let _ = DeleteDC(dc);
            if !result.ends_with("终稿") || !result.contains('…') {
                return Err(());
            }
        }
        let screen = rect(0, 0, 800, 600);
        if origin(rect(100, 50, 376, 112), screen).1 != px(112) + px(6)
            || origin(rect(600, 538, 876, 600), screen).1 >= px(538)
        {
            return Err(());
        }
        self.clear();
        self.begin();
        if self.current(ticket) || DISPLAY.with(|d| d.borrow().as_ref().is_some_and(|s| !s.words.is_empty())) {
            return Err(());
        }
        self.clear();
        Ok(())
    }
}
impl Drop for Caption {
    fn drop(&mut self) {
        self.clear();
        unsafe {
            let _ = DestroyWindow(self.h);
            if let Ok(instance) = GetModuleHandleW(None) {
                let _ = UnregisterClassW(w!("Skydiving.Caption"), Some(instance.into()));
            }
        }
    }
}

fn origin(anchor: RECT, work: RECT) -> (i32, i32) {
    let below = anchor.bottom + px(6);
    let y = if below + px(HEIGHT) <= work.bottom {
        below
    } else {
        anchor.top - px(HEIGHT) - px(6)
    };
    (
        anchor.left.clamp(work.left, (work.right - px(WIDTH)).max(work.left)),
        y.clamp(work.top, (work.bottom - px(HEIGHT)).max(work.top)),
    )
}

extern "system" fn caption_proc(h: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    unsafe {
        match msg {
            WM_ACTIVATEAPP if wp.0 == 0 => {
                let owner = HWND(GetWindowLongPtrW(h, GWLP_USERDATA) as *mut _);
                if desk::steer::correction_caption(owner)
                    || DISPLAY.with(|d| d.borrow().as_ref().is_some_and(|s| s.reply))
                {
                    let _ = ShowWindow(h, SW_HIDE);
                }
            }
            WM_MOUSEACTIVATE => return LRESULT(MA_NOACTIVATE as isize),
            WM_LBUTTONDOWN | WM_LBUTTONUP | WM_CLOSE => {
                let main = HWND(GetWindowLongPtrW(h, GWLP_USERDATA) as *mut _);
                let x = lp.0 as i16 as i32;
                let y = (lp.0 >> 16) as i16 as i32;
                DISPLAY.with(|d| {
                    let mut v = d.borrow_mut();
                    let Some(s) = v.as_mut() else {
                        return;
                    };
                    if (msg == WM_LBUTTONDOWN && !s.reply) || (msg == WM_LBUTTONUP && s.reply) {
                        return;
                    }
                    let action = if msg == WM_CLOSE || (y < px(34) && x >= px(216)) {
                        CANCEL
                    } else if s.stage == Stage::Review && y < px(34) && x >= px(157) {
                        EDIT
                    } else {
                        return;
                    };
                    // Mark a reply synchronously. A pending timer cannot
                    // commit it while Edit or Cancel waits in the UI queue.
                    if s.reply {
                        s.interrupted = Some(action);
                    }
                    let _ = PostMessageW(Some(main), ACTION, WPARAM(action), LPARAM(s.ticket));
                });
            }
            WM_PAINT => {
                let mut ps = PAINTSTRUCT::default();
                let dc = BeginPaint(h, &mut ps);
                let shown = paint(dc);
                let _ = EndPaint(h, &ps);
                DISPLAY.with(|d| {
                    if let Some(s) = d.borrow_mut().as_mut()
                        && s.reply
                        && s.automatic
                        && s.stage == Stage::Review
                    {
                        if !shown.is_empty() && shown == s.words && !dc.0.is_null() {
                            s.painted.get_or_insert_with(Instant::now);
                        } else {
                            s.automatic = false;
                            let _ = InvalidateRect(Some(h), None, false);
                        }
                    }
                });
            }
            _ => return DefWindowProcW(h, msg, wp, lp),
        }
    }
    LRESULT(0)
}

fn rect(x: i32, y: i32, r: i32, b: i32) -> RECT {
    RECT {
        left: px(x),
        top: px(y),
        right: px(r),
        bottom: px(b),
    }
}

// Use actual glyph widths, retain the end and never split a UTF-16 pair.
fn tail(dc: HDC, words: &str) -> Vec<String> {
    let mut lines = vec![String::new()];
    let mut extent = SIZE::default();
    let mut clipped = false;
    for ch in words.chars().rev() {
        let line = lines.last_mut().unwrap();
        let mut next = String::from(ch);
        next.push_str(line);
        let units: Vec<_> = next.encode_utf16().collect();
        if unsafe { GetTextExtentPoint32W(dc, &units, &mut extent).as_bool() } && extent.cx > px(WIDTH - 42) {
            if lines.len() == 3 {
                clipped = true;
                break;
            }
            lines.push(String::from(ch));
        } else {
            *line = next;
        }
    }
    lines.reverse();
    if clipped {
        lines[0].insert(0, '…');
    }
    lines
}

fn paint(dc: HDC) -> String {
    let (stage, words, reply, automatic) = DISPLAY
        .with(|d| {
            d.borrow()
                .as_ref()
                .map(|s| (s.stage, s.words.clone(), s.reply, s.automatic))
        })
        .unwrap_or((Stage::Opening, String::new(), false, false));
    let final_text = stage == Stage::Review;
    let draw = |value: &str, mut bounds: RECT, color: COLORREF| unsafe {
        let _ = SetTextColor(dc, color);
        let mut s: Vec<_> = value.encode_utf16().collect();
        if !s.is_empty() {
            DrawTextW(dc, &mut s, &mut bounds, DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX);
        }
    };
    let font = |size, weight| unsafe {
        CreateFontW(
            -px(size),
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
            w!("Microsoft YaHei UI"),
        )
    };
    unsafe {
        let bg = CreateSolidBrush(if final_text { COLORREF(0x00ecf8e8) } else { PAPER });
        FillRect(dc, &rect(0, 0, WIDTH, HEIGHT), bg);
        let _ = DeleteObject(bg.into());
        let _ = SetBkMode(dc, TRANSPARENT);
        let label = font(12, 600);
        let body = font(15, if final_text { 600 } else { 400 });
        let old = SelectObject(dc, label.into());
        let status = if reply && final_text {
            voice::reply_line(automatic)
        } else {
            voice::line(stage)
        };
        draw(status, rect(12, 3, 156, 32), TEAL);
        if final_text {
            draw(tr("编辑", "Edit"), rect(166, 3, 216, 32), TEAL);
        }
        draw(tr("取消", "Cancel"), rect(221, 3, 273, 32), INK);
        let _ = SelectObject(dc, body.into());
        let lines = tail(
            dc,
            if words.is_empty() {
                tr("等待本机转写…", "Waiting for local text…")
            } else {
                &words
            },
        );
        for (i, line) in lines.iter().enumerate() {
            let y = 32 + i as i32 * 21;
            draw(
                line,
                rect(12, y, WIDTH - 8, y + 21),
                if final_text { INK } else { COLORREF(0x00696556) },
            );
        }
        let _ = SelectObject(dc, old);
        let _ = DeleteObject(body.into());
        let _ = DeleteObject(label.into());
        lines.concat()
    }
}
