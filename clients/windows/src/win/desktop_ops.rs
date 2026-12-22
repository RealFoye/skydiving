//! Full-desktop Windows operations used by `WinCapture` and `WinInput`:
//! frontmost app, cursor position, `open "Name"`, and `tile ["App"] pos`.

use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use freefall_client_core::lines::TilePosition;
use windows::Win32::Foundation::{HWND, POINT};
use windows::Win32::Graphics::Gdi::{GetMonitorInfoW, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromWindow};
use windows::Win32::System::Com::CoTaskMemFree;
use windows::Win32::System::SystemInformation::GetSystemDirectoryW;
use windows::Win32::UI::Input::KeyboardAndMouse::IsWindowEnabled;
use windows::Win32::UI::Shell::{
    FOLDERID_Desktop, FOLDERID_Documents, FOLDERID_Downloads, FOLDERID_Pictures, KF_FLAG_DEFAULT_PATH,
    KF_FLAG_DONT_VERIFY, KF_FLAG_NOT_PARENT_RELATIVE, SHGetKnownFolderPath,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GW_OWNER, GetCursorPos, GetForegroundWindow, GetWindow, GetWindowTextLengthW, GetWindowTextW, IsIconic,
    IsZoomed, SW_MAXIMIZE, SW_RESTORE, SWP_NOZORDER, SWP_SHOWWINDOW, SetForegroundWindow, SetWindowPos, ShowWindow,
};

use super::{launch, probe};
use crate::desktop::tiling::{self, KnownFolder, OpenKind};

fn window_title(h: HWND) -> String {
    // SAFETY: bounded read of the window title.
    unsafe {
        let len = GetWindowTextLengthW(h);
        if len <= 0 {
            return String::new();
        }
        let mut buf = vec![0u16; (len as usize).min(512) + 1];
        let written = GetWindowTextW(h, &mut buf);
        String::from_utf16_lossy(&buf[..written.max(0) as usize])
    }
}

fn image_name(pid: u32) -> Option<String> {
    let path = probe::image_path(pid)?;
    path.rsplit('\\').next().map(str::to_owned)
}

fn visible_windows(own_pid: u32) -> Vec<(HWND, String, String)> {
    let mut out = Vec::new();
    for raw in probe::raw_windows() {
        let h = probe::hwnd(raw.hwnd);
        if raw.pid == 0
            || raw.pid == own_pid
            || !raw.visible
            || raw.cloaked
            || raw.tool
            // SAFETY: read-only queries on enumerated top-level HWND.
            || unsafe { GetWindow(h, GW_OWNER).is_ok() || !IsWindowEnabled(h).as_bool() }
        {
            continue;
        }
        let (owner_pid, _) = probe::owner_of(h);
        if owner_pid == 0 || owner_pid == own_pid {
            continue;
        }
        let Some(image) = image_name(owner_pid) else {
            continue;
        };
        let title = window_title(h);
        out.push((h, image, title));
    }
    out
}

fn bring_forward(h: HWND) {
    // SAFETY: restore if minimized and request foreground activation.
    unsafe {
        if IsIconic(h).as_bool() {
            let _ = ShowWindow(h, SW_RESTORE);
        }
        let _ = SetForegroundWindow(h);
    }
}

fn system_dir() -> Result<String, String> {
    let mut buf = [0u16; 260];
    // SAFETY: bounded output buffer.
    let n = unsafe { GetSystemDirectoryW(Some(&mut buf)) } as usize;
    if n == 0 || n >= buf.len() {
        return Err("open_failed: cannot locate System32".into());
    }
    String::from_utf16(&buf[..n]).map_err(|_| "open_failed: invalid system path".into())
}

fn open_folder(folder: KnownFolder) -> Result<String, String> {
    let id = match folder {
        KnownFolder::Desktop => &FOLDERID_Desktop,
        KnownFolder::Downloads => &FOLDERID_Downloads,
        KnownFolder::Documents => &FOLDERID_Documents,
        KnownFolder::Pictures => &FOLDERID_Pictures,
    };
    // SAFETY: known folder lookup without creating directories; COM string freed once.
    let path = unsafe {
        let p = SHGetKnownFolderPath(
            id,
            KF_FLAG_DEFAULT_PATH | KF_FLAG_DONT_VERIFY | KF_FLAG_NOT_PARENT_RELATIVE,
            None,
        )
        .map_err(|_| "open_not_found: folder unavailable".to_string())?;
        let text = p.to_string();
        CoTaskMemFree(Some(p.0.cast()));
        text.map_err(|_| "open_failed: invalid folder path".to_string())?
    };
    let sys = system_dir()?;
    let explorer = Path::new(&sys).parent().unwrap_or(Path::new(&sys)).join("explorer.exe");
    Command::new(explorer)
        .arg(&path)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "open_failed: explorer failed".to_string())?;
    Ok(format!("{folder:?}"))
}

pub fn frontmost_app() -> Option<String> {
    // SAFETY: read-only foreground query.
    let fg = unsafe { GetForegroundWindow() };
    if fg.0.is_null() {
        return None;
    }
    let (pid, _) = probe::owner_of(fg);
    image_name(pid)
}

pub fn cursor_pos() -> Option<[f64; 2]> {
    let mut pt = POINT::default();
    // SAFETY: plain read into valid stack struct.
    unsafe { GetCursorPos(&mut pt) }.ok()?;
    Some([f64::from(pt.x), f64::from(pt.y)])
}

pub fn open_app(raw: &str, own_pid: u32) -> Result<String, String> {
    match tiling::classify_open(raw)? {
        OpenKind::Folder(folder) => open_folder(folder),
        OpenKind::App(name) => {
            if let Some((h, _, _)) = visible_windows(own_pid)
                .into_iter()
                .find(|(_, img, title)| tiling::window_matches(img, title, &name))
            {
                bring_forward(h);
                std::thread::sleep(Duration::from_millis(120));
                return Ok(name);
            }
            launch::launch_direct(&name)?;
            let deadline = Instant::now() + Duration::from_secs(4);
            while Instant::now() < deadline {
                if let Some((h, _, _)) = visible_windows(own_pid)
                    .into_iter()
                    .find(|(_, img, title)| tiling::window_matches(img, title, &name))
                {
                    bring_forward(h);
                    return Ok(name);
                }
                std::thread::sleep(Duration::from_millis(120));
            }
            Ok(name)
        }
    }
}

pub fn tile_window(target: Option<&str>, pos: TilePosition, own_pid: u32) -> Result<String, String> {
    let hwnd = if let Some(name) = target {
        visible_windows(own_pid)
            .into_iter()
            .find(|(_, img, title)| tiling::window_matches(img, title, name))
            .map(|(h, _, _)| h)
            .ok_or_else(|| format!("no_target_app: {name}"))?
    } else {
        // SAFETY: plain foreground query.
        let fg = unsafe { GetForegroundWindow() };
        if !fg.0.is_null() && probe::pid_of(fg) != own_pid {
            fg
        } else {
            visible_windows(own_pid)
                .into_iter()
                .next()
                .map(|(h, _, _)| h)
                .ok_or_else(|| "no_target_app: no window to tile".to_string())?
        }
    };
    let mut info = MONITORINFO {
        cbSize: size_of::<MONITORINFO>() as u32,
        ..Default::default()
    };
    // SAFETY: plain monitor query for valid window handle.
    let ok = unsafe { GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mut info).as_bool() };
    if !ok {
        return Err("tile_failed: monitor info unavailable".into());
    }
    let work = [
        info.rcWork.left,
        info.rcWork.top,
        info.rcWork.right,
        info.rcWork.bottom,
    ];
    // SAFETY: restore before repositioning/resizing unless maximizing.
    unsafe {
        if IsIconic(hwnd).as_bool() || (IsZoomed(hwnd).as_bool() && pos != TilePosition::Max) {
            let _ = ShowWindow(hwnd, SW_RESTORE);
        }
        if pos == TilePosition::Max {
            let _ = ShowWindow(hwnd, SW_MAXIMIZE);
        } else {
            let [l, t, r, b] = tiling::tile_rect(work, pos);
            SetWindowPos(hwnd, None, l, t, (r - l).max(1), (b - t).max(1), SWP_NOZORDER | SWP_SHOWWINDOW)
                .map_err(|_| "tile_failed: window refused resize (it may be running as administrator)".to_string())?;
        }
        let _ = SetForegroundWindow(hwnd);
    }
    Ok(pos.as_str().to_string())
}
