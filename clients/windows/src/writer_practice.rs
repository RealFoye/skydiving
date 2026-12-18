//! An optional, local practice target in its own process. No hotkeys,
//! network, microphone, clipboard, persistence or search backend.
use super::*;
const FIELD: i32 = 501;
const SEARCH: i32 = 502;
const RESULT: i32 = 503;
const RESET: i32 = 504;
const CHECK: i32 = 507;
const CLASS: PCWSTR = w!("Skydiving.Practice");

fn respond(h: HWND, action: i32) {
    unsafe {
        let (Ok(field), Ok(result)) = (GetDlgItem(Some(h), FIELD), GetDlgItem(Some(h), RESULT)) else {
            return;
        };
        if action == RESET {
            set(field, "");
            if let Ok(check) = GetDlgItem(Some(h), CHECK) {
                SendMessageW(check, BM_SETCHECK, Some(WPARAM(0)), None);
            }
            set(result, tr("等待练习，不联网。", "Ready. No network."));
        } else if action == SEARCH {
            let input = text(field);
            let line = if input.is_empty() {
                tr("已点到搜索，输入框还是空的。", "Search received. Field is empty.").into()
            } else {
                format!("{}   {}", tr("练习成功", "Practice complete"), input)
            };
            set(result, &line);
        }
    }
}
extern "system" fn procedure(h: HWND, m: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    unsafe {
        match m {
            WM_COMMAND if w.0 >> 16 == BN_CLICKED as usize => respond(h, (w.0 & 0xffff) as i32),
            WM_DESTROY => PostQuitMessage(0),
            _ => return DefWindowProcW(h, m, w, l),
        }
    }
    LRESULT(0)
}
pub(super) fn run(check: bool) -> windows::core::Result<()> {
    // SAFETY: the UI thread owns all handles. No template dialogs or external windows.
    unsafe {
        if !check {
            let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_SYSTEM_AWARE);
        }
        let module = GetModuleHandleW(None)?;
        let class = WNDCLASSW {
            hInstance: module.into(),
            lpfnWndProc: Some(procedure),
            lpszClassName: CLASS,
            hbrBackground: HBRUSH((COLOR_WINDOW.0 + 1) as isize as *mut _),
            hCursor: LoadCursorW(None, IDC_ARROW)?,
            ..Default::default()
        };
        if RegisterClassW(&class) == 0 {
            return Err(windows::core::Error::from_thread());
        }
        let title = wide(tr("Skydiving 练习窗口", "Skydiving Practice"));
        let h = CreateWindowExW(
            WS_EX_APPWINDOW,
            CLASS,
            PCWSTR(title.as_ptr()),
            WS_OVERLAPPEDWINDOW,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            px(490),
            px(318),
            None,
            None,
            Some(module.into()),
            None,
        )?;
        let font = CreateFontW(
            -px(16),
            0,
            0,
            0,
            400,
            0,
            0,
            0,
            DEFAULT_CHARSET,
            OUT_DEFAULT_PRECIS,
            CLIP_DEFAULT_PRECIS,
            CLEARTYPE_QUALITY,
            0,
            w!("Microsoft YaHei UI"),
        );
        for (id, class, title, x, y, w, ht, style) in [
            (
                505,
                w!("STATIC"),
                tr(
                    "输入「明天开会」，再点击「搜索」。",
                    "Type a phrase. Then click Search.",
                ),
                22,
                18,
                430,
                26,
                0,
            ),
            (506, w!("STATIC"), tr("关键词", "Keyword"), 22, 60, 86, 28, 0),
            (
                FIELD,
                w!("EDIT"),
                "",
                112,
                54,
                320,
                36,
                WS_TABSTOP.0 | WS_BORDER.0 | ES_AUTOHSCROLL as u32,
            ),
            (
                SEARCH,
                w!("BUTTON"),
                tr("搜索", "Search"),
                112,
                101,
                145,
                36,
                WS_TABSTOP.0,
            ),
            (
                RESET,
                w!("BUTTON"),
                tr("重置", "Reset"),
                269,
                101,
                163,
                36,
                WS_TABSTOP.0,
            ),
            (
                CHECK,
                w!("BUTTON"),
                tr("标记重点", "Mark important"),
                112,
                147,
                300,
                32,
                WS_TABSTOP.0 | BS_AUTOCHECKBOX as u32,
            ),
            (RESULT, w!("STATIC"), "", 22, 188, 420, 62, 0x80),
        ] {
            let title = wide(title);
            let c = CreateWindowExW(
                WINDOW_EX_STYLE(0),
                class,
                PCWSTR(title.as_ptr()),
                WS_VISIBLE | WS_CHILD | WINDOW_STYLE(style),
                px(x),
                px(y),
                px(w),
                px(ht),
                Some(h),
                Some(HMENU(id as isize as *mut _)),
                Some(module.into()),
                None,
            )?;
            SendMessageW(c, WM_SETFONT, Some(WPARAM(font.0 as usize)), Some(LPARAM(1)));
        }
        respond(h, RESET);
        if check {
            let check_box = GetDlgItem(Some(h), CHECK)?;
            SendMessageW(check_box, BM_SETCHECK, Some(WPARAM(1)), None);
            let field = GetDlgItem(Some(h), FIELD)?;
            set(field, "明天开会");
            respond(h, SEARCH);
            if !text(GetDlgItem(Some(h), RESULT)?).contains("明天开会") {
                return Err(windows::core::Error::from_thread());
            }
            respond(h, RESET);
            if !text(field).is_empty() || SendMessageW(check_box, BM_GETCHECK, None, None).0 != 0 {
                return Err(windows::core::Error::from_thread());
            }
            DestroyWindow(h)?;
        } else {
            let _ = ShowWindow(h, SW_SHOW);
            let mut msg = MSG::default();
            while GetMessageW(&mut msg, None, 0, 0).0 > 0 {
                if !IsDialogMessageW(h, &msg).as_bool() {
                    let _ = TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }
            }
        }
        let _ = DeleteObject(font.into());
        let _ = UnregisterClassW(CLASS, Some(module.into()));
        Ok(())
    }
}
