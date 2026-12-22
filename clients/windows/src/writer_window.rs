//! A single native document window. The window procedure forwards events to
//! the owner loop. No callback holds a Rust borrow across a modal dialog.
//! Optional single-window snapshots require task consent. No hooks or clipboard.
use freefall_windows::document::{self, Editor, Receipt, SaveError};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
#[path = "writer_desktop.rs"]
mod desk;
#[path = "writer_practice.rs"]
mod practice;
#[path = "writer_research.rs"]
mod scope;
pub fn practice() -> windows::core::Result<()> {
    practice::run(false)
}
#[path = "writer_caption.rs"]
mod caption;
#[path = "writer_float.rs"]
mod floating;
#[path = "writer_vault.rs"]
mod vault;
#[path = "writer_voice.rs"]
mod voice;
use floating::{FLOAT_ACTION, FLOAT_OPEN, Floating};
use freefall_windows::preferences::{Binding, Preferences, Shortcut};
use freefall_windows::service::{Event, PROVIDERS, Problem, Provider, Service, Setup};
use freefall_windows::speech::{Failure, Job, Trigger};
use std::sync::{Arc, atomic::AtomicBool};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetKeyState, HOT_KEY_MODIFIERS, MOD_NOREPEAT, RegisterHotKey, UnregisterHotKey, VK_CONTROL, VK_MENU, VK_SHIFT,
};

const SETTINGS: usize = 110;
const FOLD: usize = 111;
const QUICK: usize = 112;
const PROVIDER: usize = 120;
const MODEL: usize = 121;
const KEY: usize = 122;
const REMEMBER: usize = 123;
const FORGET: usize = 124;
const SERVICE: usize = 125;
const GUIDE: usize = 126;
const NOTICE: usize = 127;
const BIND: usize = 128;
const DISABLE: usize = 129;
const KEYS: usize = 130;
const VBIND: usize = 131;
const VDISABLE: usize = 132;
const VKEYS: usize = 133;
const TALK: usize = 134;
const DESK: usize = 135;
const TARGET: usize = 136;
const REFRESH: usize = 137;
const INSPECT: usize = 138;
const REVIEW: usize = 139;
const HELP: usize = 150;
const STOP: usize = 151;
const POLICY: usize = 152;
const PICTURE: usize = 153;
const WORD: usize = 154;
const READ_TEXT: usize = 155;
const RESULTS: usize = 156;
const TO_BODY: usize = 157;
const TRANSFER: usize = 158;
const FORGET_TEXT: usize = 159;
const SUMMARIZE: usize = 160;
const AUTO_ACT: usize = 161;
const FULL_AUTH: usize = 162;
const DESK_IDS: &[usize] = &[
    READ_TEXT,
    RESULTS,
    TO_BODY,
    TRANSFER,
    FORGET_TEXT,
    SUMMARIZE,
    TARGET,
    REFRESH,
    INSPECT,
    REVIEW,
    HELP,
    10,
    POLICY,
    PICTURE,
];
const WRITING_IDS: &[usize] = &[
    3, 4, 5, QUICK, COUNT, REQUEST, GENERATE, BODY, CLEAR, SAVE, OPEN, STATUS, WORD,
];
const CONFIG_IDS: &[usize] = &[
    6, 7, 8, 9, PROVIDER, MODEL, KEY, REMEMBER, FORGET, SERVICE, GUIDE, NOTICE, BIND, DISABLE, KEYS, 11, VBIND,
    VDISABLE, VKEYS, AUTO_ACT, FULL_AUTH,
];
fn problem(err: Problem) -> &'static str {
    match err {
        Problem::Model => tr(
            "请核对模型 ID 和该账号能使用的模型。",
            "Check the model ID and its availability for your account.",
        ),
        Problem::Key => tr(
            "请填写所选平台的 API 密钥，或勾选使用已保存的密钥。",
            "Enter an API key or select the saved key for this provider.",
        ),
        Problem::Access => tr(
            "密钥被拒绝或无权限。请在设置里停止服务，再更换密钥。",
            "Key or access denied. Stop the service in Settings, then change the key.",
        ),
        Problem::Limit => tr(
            "余额不足或请求受限。未自动重试。",
            "Check credit or rate limits. This request was not retried.",
        ),
        Problem::Network => tr(
            "模型连接失败，请检查网络。没有改动正文。",
            "Could not reach the model. Check the network. Document unchanged.",
        ),
        Problem::Local => tr(
            "请检查本机模型或服务是否运行，以及模型 ID 是否正确。",
            "Check that the local model or service is running and the model ID matches.",
        ),
        Problem::Incomplete => tr(
            "回复不完整或含非文字内容。原正文保留。",
            "Incomplete or non-text response. Original document retained.",
        ),
        Problem::Invalid => tr(
            "请输入 1 至 2000 字的单行要求。",
            "Enter a one-line request of up to 2,000 characters.",
        ),
        Problem::Busy => tr("请稍候，服务尚未就绪。", "Please wait for the service."),
        Problem::Stopped | Problem::Failed => tr(
            "写作服务中断或超时。请在设置中重新启动。",
            "Service interrupted or timed out. Restart it in Settings.",
        ),
    }
}
fn name(p: Provider) -> &'static str {
    if p == Provider::ChatGPT {
        tr("ChatGPT 订阅", "ChatGPT plan")
    } else if p == Provider::OpenAI {
        tr("OpenAI API", "OpenAI API")
    } else if p == Provider::Qwen {
        tr("通义千问 (DashScope)", "Qwen (DashScope)")
    } else if p == Provider::Doubao {
        tr("豆包 (火山方舟 Ark)", "Doubao (Volcengine Ark)")
    } else if p == Provider::Sample {
        tr("离线示例（无模型）", "Offline demo (no AI)")
    } else {
        p.label()
    }
}
fn guide(p: Provider) -> &'static str {
    match p {
        Provider::ChatGPT => tr(
            "通过官方网页授权。无需 API 密钥，写作和窗口任务使用 Codex 额度。",
            "Sign in through OpenAI. Writing and window tasks use Codex plan limits. No API key.",
        ),
        Provider::OpenAI => tr(
            "OpenAI API · 填写模型 ID 和 OPENAI_API_KEY。支持写作和附窗口画面视觉任务。",
            "OpenAI API · Enter your model ID and API key. Supports writing and visual window tasks.",
        ),
        Provider::DeepSeek => tr(
            "DeepSeek API · 按账号可用的模型填写 ID。起草或窗口 AI 任务授权后请求云端。",
            "DeepSeek API · Enter your model ID. Cloud usage starts only after approval.",
        ),
        Provider::Qwen => tr(
            "通义千问（阿里云百炼 DashScope）· 填写模型 ID（如 qwen-vl-plus）和 DASHSCOPE_API_KEY，支持中文与视觉。",
            "Qwen (Alibaba Cloud DashScope) · Enter a model ID (e.g. qwen-vl-plus) and API key. Supports vision.",
        ),
        Provider::Doubao => tr(
            "豆包（火山方舟 Ark）· 模型 ID 可填模型名或 ep-... 接入点 ID，配 ARK_API_KEY，支持中文与视觉。",
            "Doubao (Volcengine Ark) · Enter a model ID or ep-... endpoint ID and API key. Supports vision.",
        ),
        Provider::OpenRouter => tr(
            "OpenRouter · 模型 ID 使用厂商名/模型名，费用由所选模型决定。",
            "OpenRouter · Use vendor/model. Charges depend on your selection.",
        ),
        Provider::Existing => tr(
            "连接自己启动的可信服务 127.0.0.1:8765。模型与计费由该服务决定。",
            "Use your own trusted server on 127.0.0.1:8765. It controls billing and model choice.",
        ),
        Provider::Sample => tr(
            "无需密钥。用模板试走写作流程，不调用模型。",
            "Try the workflow with an offline template. No model or key.",
        ),
        Provider::Ollama => tr(
            "请先运行 Ollama 并填写已下载的模型名。仅连接 127.0.0.1:11434。",
            "Run Ollama first. Use an installed model on 127.0.0.1:11434.",
        ),
        Provider::LmStudio => tr(
            "请先在 LM Studio 启动本地服务，填写模型 ID。仅连接 127.0.0.1:1234。",
            "Start the LM Studio server and enter its model ID. Uses 127.0.0.1:1234.",
        ),
    }
}
use windows::Win32::Foundation::{COLORREF, HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::Globalization::GetUserDefaultUILanguage;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::Storage::FileSystem::GetDriveTypeW;
use windows::Win32::System::{LibraryLoader::GetModuleHandleW, SystemInformation::GetSystemDirectoryW};
use windows::Win32::UI::{
    Controls::{Dialogs::*, EM_SETLIMITTEXT, EM_SETMARGINS},
    HiDpi::{
        AdjustWindowRectExForDpi, DPI_AWARENESS_CONTEXT_SYSTEM_AWARE, GetDpiForSystem, SetProcessDpiAwarenessContext,
    },
    Input::KeyboardAndMouse::{EnableWindow, IsWindowEnabled, SetFocus, VK_ESCAPE, VK_F8},
    WindowsAndMessaging::*,
};
use windows::core::{PCWSTR, PWSTR, w};

const REQUEST: usize = 101;
const GENERATE: usize = 102;
const BODY: usize = 103;
const SAVE: usize = 104;
const OPEN: usize = 105;
const CLEAR: usize = 106;
const STATUS: usize = 107;
const COUNT: usize = 108;
const ACTION: u32 = WM_APP + 1;
const EXIT: u32 = WM_APP + 2;
const RESIZE: u32 = WM_APP + 3;
const PAPER: COLORREF = COLORREF(0x00f1f7fa);
const INK: COLORREF = COLORREF(0x002d302c);
const TEAL: COLORREF = COLORREF(0x00555415);

fn tr<'a>(zh: &'a str, en: &'a str) -> &'a str {
    // SAFETY: no pointers. Includes Simplified and Traditional Chinese locales.
    if unsafe { GetUserDefaultUILanguage() } & 0x3ff == 4 {
        zh
    } else {
        en
    }
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(Some(0)).collect()
}

fn px(n: i32) -> i32 {
    // SAFETY: the process uses system DPI throughout.
    (n * unsafe { GetDpiForSystem() }.max(96) as i32 + 48) / 96
}

fn set(h: HWND, s: &str) -> bool {
    let buf = wide(s);
    // SAFETY: only used on our own live controls. Windows copies the buffer.
    unsafe { SetWindowTextW(h, PCWSTR(buf.as_ptr())).is_ok() }
}

fn text(h: HWND) -> String {
    // SAFETY: the text is read synchronously on the UI thread into a sized buffer.
    unsafe {
        let len = GetWindowTextLengthW(h);
        let mut buf = vec![0u16; len.max(0) as usize + 1];
        let n = GetWindowTextW(h, &mut buf);
        if n != len || n <= 0 {
            return String::new();
        }
        String::from_utf16(&buf[..n as usize]).unwrap_or_default()
    }
}

fn ask(h: HWND, question: &str) -> bool {
    let q = wide(question);
    // SAFETY: the owner and both UTF-16 buffers outlive the modal call.
    unsafe {
        MessageBoxW(
            Some(h),
            PCWSTR(q.as_ptr()),
            w!("Skydiving"),
            MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2,
        ) == IDYES
    }
}

pub fn startup_error() {
    let msg = wide(tr("无法打开写作窗口。", "Could not open the writing window."));
    unsafe {
        let _ = MessageBoxW(None, PCWSTR(msg.as_ptr()), w!("Skydiving"), MB_OK | MB_ICONERROR);
    }
}

fn choose_file(h: HWND, word: bool) -> Result<Option<PathBuf>, ()> {
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| ())?
        .as_millis();
    let extension = if word { "docx" } else { "txt" };
    let mut name = wide(&format!("Skydiving-{stamp}.{extension}"));
    name.resize(32768, 0);
    let title = wide(if word {
        tr("新建 Word 文档", "Create Word document")
    } else {
        tr("新建纯文本文档", "Create a text document")
    });
    let mut dialog = OPENFILENAMEW {
        lStructSize: size_of::<OPENFILENAMEW>() as u32,
        hwndOwner: h,
        lpstrTitle: PCWSTR(title.as_ptr()),
        lpstrFile: PWSTR(name.as_mut_ptr()),
        nMaxFile: name.len() as u32,
        lpstrFilter: if word {
            w!("Word (*.docx)\0*.docx\0")
        } else {
            w!("UTF-8 (*.txt)\0*.txt\0")
        },
        lpstrDefExt: if word { w!("docx") } else { w!("txt") },
        Flags: OFN_EXPLORER
            | OFN_NOCHANGEDIR
            | OFN_PATHMUSTEXIST
            | OFN_NOTESTFILECREATE
            | OFN_DONTADDTORECENT
            | OFN_HIDEREADONLY
            | OFN_NODEREFERENCELINKS,
        ..Default::default()
    };
    // SAFETY: allocated buffers and owner remain valid throughout GetSaveFileNameW.
    unsafe {
        if !GetSaveFileNameW(&mut dialog).as_bool() {
            return if CommDlgExtendedError().0 == 0 {
                Ok(None)
            } else {
                Err(())
            };
        }
        let path = String::from_utf16(&name[..name.iter().position(|&c| c == 0).ok_or(())?]).map_err(|_| ())?;
        let supported = if word {
            document::windows_word_path(&path)
        } else {
            document::windows_text_path(&path)
        };
        if !supported || GetDriveTypeW(PCWSTR(wide(&path[..3]).as_ptr())) != 3 {
            return Err(());
        }
        Ok(Some(PathBuf::from(path)))
    }
}

fn notepad(path: &Path) -> bool {
    let mut buf = [0u16; 1024];
    // SAFETY: size is supplied by the binding. Never search PATH for a program.
    let n = unsafe { GetSystemDirectoryW(Some(&mut buf)) } as usize;
    if n == 0 || n >= buf.len() {
        return false;
    }
    let Ok(dir) = String::from_utf16(&buf[..n]) else {
        return false;
    };
    Command::new(Path::new(&dir).join("notepad.exe"))
        .arg(path)
        .spawn()
        .is_ok()
}

// Also delivered while MessageBox runs its own nested loop. Returning to
// Skydiving cannot recover a launch approval invalidated by an app switch.
thread_local! {
    static APP_FOCUS_CHANGES: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    // Record edits synchronously, including an edit followed by Undo.
    static ROUTE_EDITS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    // Includes edits undone before the next speech timer and queued Stop.
    static REPLY_EDITS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

extern "system" fn proc(h: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    // SAFETY: Win32 supplies the documented handles and message-specific parameters.
    // WM_APP notifications carry only scalar ids, never borrowed pointers.
    unsafe {
        match msg {
            WM_ACTIVATEAPP if wp.0 == 0 => {
                desk::steer::emergency(h);
                APP_FOCUS_CHANGES.set(APP_FOCUS_CHANGES.get().wrapping_add(1));
            }
            WM_COMMAND => {
                let code = (wp.0 >> 16) as u32;
                let id = wp.0 & 0xffff;
                if matches!((id, code), (desk::steer::DELTA, EN_CHANGE) | (STOP | FOLD, BN_CLICKED)) {
                    REPLY_EDITS.set(REPLY_EDITS.get().wrapping_add(1));
                }
                if matches!(
                    (id, code),
                    (REQUEST, EN_CHANGE) | (POLICY, CBN_SELCHANGE) | (PICTURE, BN_CLICKED)
                ) {
                    ROUTE_EDITS.set(ROUTE_EDITS.get().wrapping_add(1));
                }
                if id == STOP && code == BN_CLICKED {
                    desk::steer::emergency(h);
                }
                if id == TARGET {
                    if code == CBN_SELCHANGE
                        && GetForegroundWindow() == h
                        && GetDlgItem(Some(h), TARGET as i32).is_ok_and(|list| {
                            list.0 as isize == lp.0
                                && IsWindowVisible(list).as_bool()
                                && IsWindowEnabled(list).as_bool()
                        })
                    {
                        let _ = PostMessageW(Some(h), ACTION, WPARAM(TARGET), LPARAM(0));
                    }
                } else if desk::steer::action(id) {
                    if let Some(ticket) = desk::steer::notification(h, id, code, lp) {
                        let _ = PostMessageW(Some(h), ACTION, WPARAM(id), LPARAM(ticket));
                    }
                } else if scope::action(id) {
                    if scope::notice(h, id, code, lp) {
                        let _ = PostMessageW(Some(h), ACTION, WPARAM(id), LPARAM(0));
                    }
                } else if desk::lanes::actions(id) {
                    if let Some(ticket) = desk::lanes::notification(h, id, code, lp) {
                        let _ = PostMessageW(Some(h), ACTION, WPARAM(id), LPARAM(ticket));
                    }
                } else if code == BN_CLICKED
                    || code == EN_CHANGE
                    || (matches!(wp.0 & 0xffff, PROVIDER | POLICY | RESULTS) && code == CBN_SELCHANGE)
                {
                    let _ = PostMessageW(Some(h), ACTION, WPARAM(wp.0 & 0xffff), LPARAM(0));
                }
            }
            WM_ACTIVATE if (wp.0 & 0xffff) == WA_INACTIVE as usize => {
                REPLY_EDITS.set(REPLY_EDITS.get().wrapping_add(1));
                scope::emergency(h);
                desk::lanes::emergency(h);
                return DefWindowProcW(h, msg, wp, lp);
            }
            WM_SYSCOMMAND if wp.0 & 0xfff0 == SC_MINIMIZE as usize => {
                REPLY_EDITS.set(REPLY_EDITS.get().wrapping_add(1));
                let _ = PostMessageW(Some(h), ACTION, WPARAM(FOLD), LPARAM(0));
            }
            WM_CLOSE => {
                REPLY_EDITS.set(REPLY_EDITS.get().wrapping_add(1));
                desk::steer::emergency(h);
                scope::emergency(h);
                let _ = PostMessageW(Some(h), EXIT, WPARAM(0), LPARAM(0));
            }
            WM_DESTROY => PostQuitMessage(0),
            WM_SIZE => {
                let _ = PostMessageW(Some(h), RESIZE, WPARAM(0), LPARAM(0));
            }
            WM_GETMINMAXINFO => {
                let info = &mut *(lp.0 as *mut MINMAXINFO);
                info.ptMinTrackSize.x = px(590);
                info.ptMinTrackSize.y = px(545);
            }
            WM_CTLCOLORSTATIC => {
                let dc = HDC(wp.0 as *mut _);
                let id = GetDlgCtrlID(HWND(lp.0 as *mut _));
                let _ = SetBkColor(dc, PAPER);
                let _ = SetTextColor(
                    dc,
                    desk::lanes::color(id as usize).unwrap_or(if matches!(id, 1 | 2 | 107 | 108) { TEAL } else { INK }),
                );
                return LRESULT(GetClassLongPtrW(h, GCLP_HBRBACKGROUND) as isize);
            }
            _ => return DefWindowProcW(h, msg, wp, lp),
        }
    }
    LRESULT(0)
}

struct Window {
    h: HWND,
    offline_check: bool,
    float: Floating,
    caption: caption::Caption,
    folded: bool,
    editor: Editor,
    worker: Option<Service>,
    login: Option<freefall_windows::portable::Login>,
    active_key: String,
    pending: Option<Arc<AtomicBool>>,
    prefs: Preferences,
    path: Option<PathBuf>,
    confirmed: bool,
    float_note: Option<&'static str>,
    settings: bool,
    recording: bool,
    binding: Binding,
    binding_voice: bool,
    voice_binding: Binding,
    voice: Option<Job>,
    steer_voice: Option<isize>,
    reply_voice: Option<desk::answer::Recording>,
    desktop: desk::Panel,
    scope: scope::Panel,
    save_warning: Option<&'static str>,
    last_body: String,
    fonts: [HFONT; 4],
}

impl Drop for Window {
    fn drop(&mut self) {
        self.editor.stop();
        self.worker = None;
        self.voice = None;
        self.scope.cancel();
        self.desktop.cancel();
        self.register(None, false);
        self.register(None, true);
        // SAFETY: window, class and GDI resources are owned by this UI thread.
        unsafe {
            let _ = KillTimer(Some(self.h), 1);
            let _ = KillTimer(Some(self.h), desk::lanes::TIMER);
            let _ = DestroyWindow(self.h);
            if let Ok(instance) = GetModuleHandleW(None) {
                let _ = UnregisterClassW(Self::class(!self.offline_check), Some(instance.into()));
            }
            for font in self.fonts {
                let _ = DeleteObject(font.into());
            }
            // UnregisterClassW releases the class background brush.
        }
    }
}

impl Window {
    fn class(normal: bool) -> PCWSTR {
        if normal {
            w!("Skydiving.Writer.Main")
        } else {
            w!("Skydiving.Writer.Check")
        }
    }

    fn new(path: Option<PathBuf>, offline_check: bool) -> windows::core::Result<Self> {
        // SAFETY: process initialization precedes any UI. All controls live on this thread.
        unsafe {
            let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_SYSTEM_AWARE);
            let instance = GetModuleHandleW(None)?;
            let class = Self::class(!offline_check);
            let paper = CreateSolidBrush(PAPER);
            let wc = WNDCLASSW {
                hInstance: instance.into(),
                lpszClassName: class,
                lpfnWndProc: Some(proc),
                hCursor: LoadCursorW(None, IDC_ARROW)?,
                hbrBackground: paper,
                ..Default::default()
            };
            if RegisterClassW(&wc) == 0 {
                return Err(windows::core::Error::from_thread());
            }
            let mut rect = RECT {
                left: 0,
                top: 0,
                right: px(634),
                bottom: px(548),
            };
            AdjustWindowRectExForDpi(
                &mut rect,
                WS_OVERLAPPEDWINDOW,
                false,
                WS_EX_CONTROLPARENT,
                GetDpiForSystem(),
            )?;
            let h = CreateWindowExW(
                WS_EX_CONTROLPARENT,
                class,
                w!("Skydiving"),
                WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
                CW_USEDEFAULT,
                CW_USEDEFAULT,
                rect.right - rect.left,
                rect.bottom - rect.top,
                None,
                None,
                Some(instance.into()),
                None,
            )?;
            let font = |size, weight| {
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
                    if tr("zh", "en") == "zh" {
                        w!("Microsoft YaHei UI")
                    } else {
                        w!("Segoe UI")
                    },
                )
            };
            let prefs = path.as_deref().and_then(Preferences::load).unwrap_or_default();
            let mut win = Self {
                h,
                offline_check,
                float: Floating::new(h)?,
                caption: caption::Caption::new(h)?,
                folded: false,
                editor: Editor::default(),
                worker: None,
                login: None,
                active_key: String::new(),
                pending: None,
                prefs,
                path,
                settings: false,
                confirmed: false,
                float_note: None,
                recording: false,
                binding: Binding::default(),
                binding_voice: false,
                voice_binding: Binding::default(),
                voice: None,
                steer_voice: None,
                reply_voice: None,
                desktop: desk::Panel::default(),
                scope: scope::Panel::default(),
                save_warning: None,
                last_body: String::new(),
                fonts: [font(13, 400), font(15, 600), font(25, 700), font(16, 400)],
            };
            let control =
                |id: usize, class: PCWSTR, title: &str, style: u32, font: usize| -> windows::core::Result<()> {
                    let buf = wide(title);
                    let child = CreateWindowExW(
                        WINDOW_EX_STYLE(0),
                        class,
                        PCWSTR(buf.as_ptr()),
                        WS_CHILD | WS_VISIBLE | WINDOW_STYLE(style),
                        0,
                        0,
                        1,
                        1,
                        Some(h),
                        Some(HMENU(id as *mut _)),
                        Some(instance.into()),
                        None,
                    )?;
                    SendMessageW(
                        child,
                        WM_SETFONT,
                        Some(WPARAM(win.fonts[font].0 as usize)),
                        Some(LPARAM(1)),
                    );
                    Ok(())
                };
            let label = |id, title, font| control(id, w!("STATIC"), title, 0x80, font); // SS_NOPREFIX
            let button = |id, title| control(id, w!("BUTTON"), title, WS_TABSTOP.0 | BS_PUSHBUTTON as u32, 1);
            let field = (WS_TABSTOP | WS_BORDER).0;
            label(1, "Skydiving", 2)?;
            label(2, "", 0)?;
            button(QUICK, tr("启动服务", "Start service"))?;
            button(SETTINGS, tr("模型与快捷键", "Settings"))?;
            button(FOLD, tr("收起", "Float"))?;
            label(6, tr("模型服务", "Provider"), 1)?;
            control(
                PROVIDER,
                w!("COMBOBOX"),
                "",
                WS_TABSTOP.0 | WS_VSCROLL.0 | CBS_DROPDOWNLIST as u32,
                3,
            )?;
            for p in PROVIDERS {
                let value = wide(name(p));
                SendMessageW(
                    win.child(PROVIDER),
                    CB_ADDSTRING,
                    None,
                    Some(LPARAM(value.as_ptr() as isize)),
                );
            }
            let index = PROVIDERS.iter().position(|p| *p == win.prefs.provider).unwrap_or(0);
            SendMessageW(win.child(PROVIDER), CB_SETCURSEL, Some(WPARAM(index)), None);
            label(7, tr("模型 ID", "Model ID"), 1)?;
            control(MODEL, w!("EDIT"), "", field | ES_AUTOHSCROLL as u32, 3)?;
            label(8, tr("API 密钥", "API key"), 1)?;
            control(KEY, w!("EDIT"), "", field | (ES_AUTOHSCROLL | ES_PASSWORD) as u32, 3)?;
            control(
                REMEMBER,
                w!("BUTTON"),
                tr(
                    "记住密钥（Windows 凭据，取消则仅本次）",
                    "Remember in Windows Credentials (uncheck for this session only)",
                ),
                WS_TABSTOP.0 | BS_AUTOCHECKBOX as u32,
                0,
            )?;
            button(FORGET, tr("忘记密钥", "Forget key"))?;
            button(SERVICE, tr("启动服务", "Start service"))?;
            label(GUIDE, "", 0)?;
            label(NOTICE, "", 0)?;
            label(9, tr("展开 / 收起", "Show / hide"), 1)?;
            button(BIND, tr("更改快捷键", "Change keys"))?;
            button(DISABLE, tr("停用", "Disable"))?;
            label(KEYS, "", 1)?;
            label(11, tr("按住说话", "Hold to talk"), 1)?;
            button(VBIND, tr("更改快捷键", "Change keys"))?;
            button(VDISABLE, tr("停用", "Disable"))?;
            label(VKEYS, "", 1)?;
            control(
                AUTO_ACT,
                w!("BUTTON"),
                tr(
                    "免确认执行常规单窗口操作（高风险按钮、跨窗口传值与视觉点拖仍需确认）",
                    "Skip review for routine in-window actions (high-risk buttons, transfers & pointer gestures still confirm)",
                ),
                WS_TABSTOP.0 | BS_CHECKBOX as u32,
                0,
            )?;
            SendMessageW(
                win.child(AUTO_ACT),
                BM_SETCHECK,
                Some(WPARAM(usize::from(win.prefs.auto_actions_v1))),
                None,
            );
            control(
                FULL_AUTH,
                w!("BUTTON"),
                tr(
                    "全权模式：执行任务时不再询问（密码框和危险系统命令仍不碰）",
                    "Full authority: never ask during a task (password fields and dangerous commands stay off limits)",
                ),
                WS_TABSTOP.0 | BS_CHECKBOX as u32,
                0,
            )?;
            SendMessageW(
                win.child(FULL_AUTH),
                BM_SETCHECK,
                Some(WPARAM(usize::from(win.prefs.full_authority_v1))),
                None,
            );
            label(3, tr("写作要求（可选）", "Writing request (optional)"), 1)?;
            control(REQUEST, w!("EDIT"), "", field | ES_AUTOHSCROLL as u32, 3)?;
            button(GENERATE, tr("AI 起草", "Draft with AI"))?;
            button(TALK, tr("按住说话", "Hold to talk"))?;
            button(STOP, tr("取消", "Cancel"))?;
            button(DESK, tr("单窗口操作", "One window"))?;
            label(
                4,
                tr("语音本机识别，点击起草才发送。", "Local voice. Only Draft sends."),
                0,
            )?;
            label(10, tr("选择一个目标窗口", "Choose one window"), 1)?;
            control(
                TARGET,
                w!("COMBOBOX"),
                "",
                WS_TABSTOP.0 | WS_VSCROLL.0 | CBS_DROPDOWNLIST as u32,
                3,
            )?;
            button(REFRESH, tr("刷新窗口", "Refresh"))?;
            button(INSPECT, tr("查看控件", "Controls"))?;
            button(READ_TEXT, tr("读内容", "Read text"))?;
            desk::lanes::build(&control)?;
            desk::steer::build(&control)?;
            scope::build(&control)?;
            control(
                RESULTS,
                w!("COMBOBOX"),
                "",
                WS_TABSTOP.0 | WS_VSCROLL.0 | CBS_DROPDOWNLIST as u32,
                0,
            )?;
            button(TO_BODY, tr("转写作", "To draft"))?;
            button(SUMMARIZE, tr("AI 整理", "AI edit"))?;
            button(TRANSFER, tr("填到窗口", "Fill here"))?;
            button(FORGET_TEXT, tr("清除", "Clear"))?;
            button(REVIEW, tr("预览操作", "Preview"))?;
            control(
                POLICY,
                w!("COMBOBOX"),
                "",
                WS_TABSTOP.0 | WS_VSCROLL.0 | CBS_DROPDOWNLIST as u32,
                0,
            )?;
            for option in [
                tr("本地指令 · 逐步核对", "Local · review each step"),
                tr("AI · 逐步核对", "AI · review each step"),
                tr("AI · 只指引", "AI · guide only"),
                tr("AI · 自动填空，其余核对", "AI · auto-fill, review others"),
                tr("AI · 全桌面接管（对标 Mac）", "AI · full desktop (Mac parity)"),
            ]
            .into_iter()
            .chain(
                freefall_windows::portable::available()
                    .then(|| tr("AI · 单窗口内置大脑，逐步核对", "AI · bundled planner, review")),
            ) {
                let value = wide(option);
                SendMessageW(
                    win.child(POLICY),
                    CB_ADDSTRING,
                    None,
                    Some(LPARAM(value.as_ptr() as isize)),
                );
            }
            SendMessageW(win.child(POLICY), CB_SETCURSEL, Some(WPARAM(0)), None);
            control(
                PICTURE,
                w!("BUTTON"),
                tr("附窗口画面", "Include window image"),
                WS_TABSTOP.0 | BS_AUTOCHECKBOX as u32,
                0,
            )?;
            control(
                HELP,
                w!("EDIT"),
                "",
                field | WS_VSCROLL.0 | (ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL) as u32,
                0,
            )?;
            label(5, tr("正文", "Document"), 1)?;
            label(COUNT, "", 0)?;
            control(
                BODY,
                w!("EDIT"),
                "",
                field | WS_VSCROLL.0 | (ES_MULTILINE | ES_WANTRETURN | ES_AUTOVSCROLL) as u32,
                3,
            )?;
            label(
                STATUS,
                tr(
                    "新建 TXT 或 Word 文档，不覆盖已有文件。",
                    "Create TXT or Word documents. No overwriting.",
                ),
                0,
            )?;
            button(CLEAR, tr("新建", "New"))?;
            button(SAVE, tr("存为 TXT", "Save TXT"))?;
            button(WORD, tr("存为 Word", "Save Word"))?;
            button(OPEN, tr("保存并用记事本打开", "Save and open in Notepad"))?;
            for id in [REQUEST, BODY] {
                let edit = win.child(id);
                SendMessageW(edit, EM_SETLIMITTEXT, Some(WPARAM(1_048_576)), None);
                let pad = px(10) as isize;
                SendMessageW(edit, EM_SETMARGINS, Some(WPARAM(3)), Some(LPARAM(pad | pad << 16)));
            }
            win.layout();
            win.reset_provider();
            win.page(false);
            Ok(win)
        }
    }

    fn show_binding(&self) {
        for (voice, bind, keys, change) in [
            (false, &self.binding, KEYS, BIND),
            (true, &self.voice_binding, VKEYS, VBIND),
        ] {
            let shortcut = bind
                .current()
                .map(|(_, key)| key.display())
                .unwrap_or_else(|| tr("未启用", "Off").into());
            set(self.child(keys), &shortcut);
            set(
                self.child(change),
                if self.recording && voice == self.binding_voice {
                    tr("按下组合键…", "Press keys…")
                } else {
                    tr("更改快捷键", "Change keys")
                },
            );
        }
    }
    fn update_float(&self) {
        let line = if let Some(job) = &self.voice {
            voice::line(job.stage).to_string()
        } else if self.desktop.busy() {
            tr("正在处理窗口", "Window task").into()
        } else if self.editor.busy() {
            tr("正在起草…", "Drafting…").to_string()
        } else if self.editor.needs_review() {
            tr("请核对文件", "Check the file").into()
        } else if (self.binding.current().is_none() && self.prefs.shortcut.is_some())
            || (self.voice_binding.current().is_none() && self.prefs.voice.is_some())
        {
            tr("快捷键冲突，点击设置", "Shortcut unavailable").into()
        } else if self.worker.is_some() && !self.worker.as_ref().is_some_and(Service::ready) {
            tr("正在启动…", "Starting…").into()
        } else if let Some(note) = self.float_note {
            note.into()
        } else if let Some((_, key)) = self.voice_binding.current().filter(|_| !self.settings || self.folded) {
            format!("{} {}", tr("按住", "Hold"), key.display().replace(' ', ""))
        } else if let Some((_, key)) = self.binding.current() {
            key.display()
        } else {
            tr("点击打开写作", "Open writer").into()
        };
        self.float
            .update(&line, self.editor.busy() || self.voice.is_some() || self.desktop.busy());
    }
    fn fold(&mut self, folded: bool) {
        self.desktop.clear_choice();
        self.recording = false;
        if folded && self.scope.open {
            self.close_scope();
        }
        if folded && self.desktop.busy() && !self.desktop.full_desktop_active() {
            self.end_desktop();
        }
        self.clear_mark();
        if folded && self.desktop.has_reading() {
            self.clear_results();
            self.refresh();
        }
        self.folded = folded;
        if !folded {
            self.float_note = None;
        }
        self.show_binding();
        self.update_float();
        if self.offline_check {
            return;
        }
        unsafe {
            if folded {
                self.float.show(true);
                let _ = ShowWindow(self.h, SW_HIDE);
            } else {
                self.float.show(false);
                let _ = ShowWindow(self.h, SW_SHOW);
                let _ = SetForegroundWindow(self.h);
                let focus = if self.settings {
                    if self.worker.is_none() { PROVIDER } else { SETTINGS }
                } else if self.desktop.parallel() {
                    self.lane_focus()
                } else if self.editor.busy() {
                    GENERATE
                } else {
                    REQUEST
                };
                let _ = SetFocus(Some(self.child(focus)));
            }
        }
    }
    fn register(&mut self, key: Option<Shortcut>, voice: bool) -> bool {
        let window = self.h;
        let offset = if voice { 2 } else { 0 };
        let slot = if voice {
            &mut self.voice_binding
        } else {
            &mut self.binding
        };
        slot.change(
            key,
            |id, b| unsafe {
                RegisterHotKey(
                    Some(window),
                    id + offset,
                    HOT_KEY_MODIFIERS(b.modifiers) | MOD_NOREPEAT,
                    b.key,
                )
                .is_ok()
            },
            |id| unsafe { UnregisterHotKey(Some(window), id + offset).is_ok() },
        )
    }
    fn bind(&mut self, key: Option<Shortcut>) {
        self.recording = false;
        let other = if self.binding_voice {
            self.prefs.shortcut
        } else {
            self.prefs.voice
        };
        let note = if (key.is_some() && key == other) || !self.register(key, self.binding_voice) {
            tr(
                "快捷键已被占用或不可用，原设置保留。请试其他组合。",
                "Shortcut unavailable. Your previous choice is unchanged.",
            )
        } else {
            if self.binding_voice {
                self.prefs.voice = key;
            } else {
                self.prefs.shortcut = key;
            }
            if self.persist() {
                if key.is_some() && self.binding_voice {
                    tr(
                        "已保存，按住说话，松开识别。",
                        "Saved. Hold to talk and release to transcribe.",
                    )
                } else if key.is_some() {
                    tr(
                        "快捷键已生效。按一次展开，再按一次收起。",
                        "Shortcut saved. Press once to open and again to collapse.",
                    )
                } else {
                    tr(
                        "全局快捷键已停用，悬浮窗仍可使用。",
                        "Shortcut disabled. You can still click the floating window.",
                    )
                }
            } else {
                tr(
                    "快捷键仅本次生效，未能保存设置。",
                    "Shortcut changed for this session only. Settings could not be saved.",
                )
            }
        };
        self.tell(note);
        self.show_binding();
        self.update_float();
    }
    fn record(&mut self, key: u32) {
        if key == VK_ESCAPE.0 as u32 {
            self.recording = false;
            self.show_binding();
            self.tell(tr(
                "已取消更改，原快捷键保留。",
                "Cancelled. Original shortcut unchanged.",
            ));
            return;
        }
        if matches!(key,16..=18|91|92|160..=165) {
            return;
        }
        let mut modifiers = 0u32;
        for (k, flag) in [(VK_CONTROL, 2), (VK_SHIFT, 4), (VK_MENU, 1)] {
            if unsafe { GetKeyState(k.0 as i32) } < 0 {
                modifiers |= flag;
            }
        }
        let shortcut = Shortcut { modifiers, key };
        if shortcut.valid() {
            self.bind(Some(shortcut));
        } else {
            self.tell(tr(
                "请按 Ctrl、Alt、Shift 中至少两个，加字母、数字或 F1–F11。Esc 取消。",
                "Use two of Ctrl, Alt, Shift plus A–Z, 0–9 or F1–F11. Esc cancels.",
            ));
        }
    }
    fn child(&self, id: usize) -> HWND {
        // SAFETY: only ids created in new() are used.
        unsafe { GetDlgItem(Some(self.h), id as i32).unwrap_or_default() }
    }

    fn layout(&self) {
        // SAFETY: all window handles refer to owned controls.
        unsafe {
            let mut r = RECT::default();
            if GetClientRect(self.h, &mut r).is_err() || r.bottom == 0 {
                return;
            }
            let w = r.right;
            let bottom = r.bottom;
            let p = px(24);
            let place = |id, x, y, width, height| {
                let _ = MoveWindow(self.child(id), x, y, width, height, true);
            };
            place(1, p, px(11), px(162), px(35));
            place(2, p, px(44), w - 2 * p, px(20));
            place(QUICK, w - p - px(344), px(11), px(125), px(32));
            place(SETTINGS, w - p - px(211), px(11), px(127), px(32));
            place(FOLD, w - p - px(76), px(11), px(76), px(32));
            place(6, p, px(75), px(195), px(22));
            place(PROVIDER, p, px(103), px(212), px(210));
            place(7, p + px(226), px(75), w - 2 * p - px(226), px(22));
            place(MODEL, p + px(226), px(100), w - 2 * p - px(226), px(32));
            place(GUIDE, p, px(141), w - 2 * p, px(40));
            place(8, p, px(190), px(80), px(23));
            place(KEY, p + px(90), px(183), w - 2 * p - px(90), px(32));
            place(REMEMBER, p, px(224), w - 2 * p - px(123), px(30));
            place(FORGET, w - p - px(116), px(223), px(116), px(32));
            place(SERVICE, p, px(268), px(158), px(39));
            place(9, p, px(333), px(117), px(30));
            place(KEYS, p + px(114), px(333), w - 2 * p - px(338), px(30));
            place(BIND, w - p - px(218), px(326), px(127), px(35));
            place(DISABLE, w - p - px(83), px(326), px(83), px(35));
            place(11, p, px(376), px(115), px(30));
            place(VKEYS, p + px(114), px(376), w - 2 * p - px(338), px(30));
            place(VBIND, w - p - px(218), px(369), px(127), px(35));
            place(VDISABLE, w - p - px(83), px(369), px(83), px(35));
            place(AUTO_ACT, p, px(412), w - 2 * p, px(28));
            place(FULL_AUTH, p, px(444), w - 2 * p, px(28));
            place(NOTICE, p, px(478), w - 2 * p, bottom - px(484));
            place(3, p, px(68), w - 2 * p, px(24));
            place(REQUEST, p, px(96), w - 2 * p - px(144), px(34));
            place(GENERATE, w - p - px(134), px(95), px(134), px(36));
            place(TALK, p, px(137), px(122), px(32));
            place(STOP, p, px(137), px(122), px(32));
            place(DESK, p + px(132), px(137), px(122), px(32));
            place(4, p + px(395), px(136), w - 2 * p - px(395), px(39));
            place(REVIEW, w - p - px(134), px(95), px(134), px(36));
            place(10, p, px(179), w - 2 * p, px(24));
            place(TARGET, p, px(206), w - 2 * p - px(218), px(230));
            place(REFRESH, w - p - px(210), px(205), px(101), px(32));
            place(INSPECT, w - p - px(101), px(205), px(101), px(32));
            place(POLICY, p, px(246), w - 2 * p - px(216), px(202));
            place(PICTURE, w - p - px(203), px(245), px(202), px(32));
            place(READ_TEXT, p, px(285), px(87), px(32));
            place(RESULTS, p + px(92), px(286), w - 2 * p - px(419), px(205));
            place(TO_BODY, w - p - px(322), px(285), px(81), px(32));
            place(SUMMARIZE, w - p - px(236), px(285), px(73), px(32));
            place(TRANSFER, w - p - px(158), px(285), px(86), px(32));
            place(FORGET_TEXT, w - p - px(67), px(285), px(67), px(32));
            place(HELP, p, px(325), w - 2 * p, bottom - px(402));
            place(5, p, px(179), px(158), px(24));
            place(COUNT, w - p - px(135), px(181), px(135), px(20));
            place(BODY, p, px(205), w - 2 * p, bottom - px(327));
            place(
                STATUS,
                p,
                bottom - if self.desktop.open { px(69) } else { px(110) },
                w - 2 * p,
                px(55),
            );
            place(CLEAR, p, bottom - px(59), px(82), px(37));
            place(WORD, w - p - px(443), bottom - px(59), px(106), px(37));
            place(SAVE, w - p - px(329), bottom - px(59), px(94), px(37));
            place(OPEN, w - p - px(228), bottom - px(59), px(228), px(37));
            self.layout_lanes(w, bottom, p);
            self.layout_scope(w, bottom, p);
            self.layout_steering(w, p);
        }
    }

    fn status(&self, msg: &str) {
        set(self.child(STATUS), msg);
    }

    fn refresh(&self) {
        let busy = self.editor.busy();
        let blocked = self.voice.is_some() || self.desktop.busy();
        let body = text(self.child(BODY));
        let locked = self.editor.needs_review();
        let can_save = !busy && !locked && document::valid_text(&body) && !self.editor.saved(&body);
        let n = document::character_count(&body);
        set(self.child(COUNT), &format!("{n} / 32 000"));
        set(
            self.child(GENERATE),
            if busy {
                tr("停止", "Stop")
            } else if self.worker.is_some() && self.prefs.provider == Provider::Sample {
                tr("试用模板", "Try demo")
            } else {
                tr("AI 起草", "Draft with AI")
            },
        );
        // SAFETY: only our own controls. While composing no user edits can be replaced.
        unsafe {
            for (id, on) in [
                (BODY, !busy),
                (SETTINGS, !blocked),
                (TALK, !busy && !blocked),
                (DESK, !busy && !blocked),
                (TARGET, !blocked),
                (POLICY, !blocked),
                (REVIEW, !blocked),
                (INSPECT, !blocked),
                (READ_TEXT, !blocked),
                (RESULTS, !blocked && self.desktop.has_results()),
                (TRANSFER, !blocked && self.desktop.has_results()),
                (TO_BODY, !blocked && !locked && self.desktop.has_results()),
                (SUMMARIZE, !blocked && !locked && self.desktop.has_results()),
                (FORGET_TEXT, !blocked && self.desktop.has_reading()),
                (REFRESH, !blocked),
                (REQUEST, !busy && !self.desktop.busy()),
                (CLEAR, !busy && !blocked),
                (SAVE, can_save && !blocked),
                (OPEN, can_save && !blocked),
                (WORD, can_save && !blocked),
                (
                    GENERATE,
                    busy || (!blocked && !locked && !text(self.child(REQUEST)).trim().is_empty()),
                ),
            ] {
                let _ = EnableWindow(self.child(id), on);
            }
        }
        unsafe {
            for (id, on) in [(TALK, !blocked), (STOP, blocked), (DESK, true)] {
                let _ = ShowWindow(self.child(id), if on && !self.settings { SW_SHOW } else { SW_HIDE });
            }
        }
        if self.desktop.open {
            self.policy_changed();
        }
        self.setup_controls();
        self.refresh_lanes();
        self.refresh_scope();
        self.refresh_steering();
    }
    fn selected(&self) -> Provider {
        let idx = unsafe { SendMessageW(self.child(PROVIDER), CB_GETCURSEL, None, None).0 };
        PROVIDERS.get(idx as usize).copied().unwrap_or(Provider::Sample)
    }
    fn tell(&self, s: &str) {
        set(self.child(NOTICE), s);
    }
    fn page(&mut self, settings: bool) {
        self.desktop.clear_choice();
        self.settings = settings;
        self.recording = false;
        unsafe {
            for (ids, show) in [
                (WRITING_IDS, !settings && !self.desktop.open),
                (CONFIG_IDS, settings),
                (DESK_IDS, self.desktop.open),
            ] {
                for id in ids {
                    let _ = ShowWindow(self.child(*id), if show { SW_SHOW } else { SW_HIDE });
                }
            }
            if self.desktop.open {
                for id in [3, REQUEST, 4, STATUS] {
                    let _ = ShowWindow(self.child(id), SW_SHOW);
                }
            }
            let _ = SetFocus(Some(self.child(if settings { PROVIDER } else { REQUEST })));
        }
        set(
            self.child(SETTINGS),
            if self.desktop.open {
                tr("练习窗口", "Practice")
            } else if settings {
                tr("返回写作", "Back to writing")
            } else {
                tr("模型与快捷键", "Settings")
            },
        );
        self.refresh();
    }
    fn reset_provider(&self) {
        let p = self.selected();
        set(self.child(KEY), "");
        let current = p == self.prefs.provider;
        set(self.child(MODEL), if current { &self.prefs.model } else { p.model() });
        set(self.child(GUIDE), guide(p));
        unsafe {
            SendMessageW(
                self.child(REMEMBER),
                BM_SETCHECK,
                Some(WPARAM(usize::from(p.cloud() && !self.prefs.session_only))),
                None,
            );
        }
        if p == Provider::ChatGPT {
            self.tell(tr(
                "首次登录会从 OpenAI 下载并校验约 128 MB 的组件。",
                "First sign-in downloads a verified 128 MB component from OpenAI.",
            ));
            return;
        }
        self.tell(if p.cloud() && self.prefs.session_only {
            tr("仅本次使用，请输入密钥。", "Session only. Enter your key.")
        } else if current && self.prefs.remember {
            tr(
                "上次已记住密钥。留空点「启动服务」即可复用，输入新密钥可替换。",
                "Key saved last time. Leave blank to reuse it or enter a replacement.",
            )
        } else if p.cloud() {
            tr(
                "点「启动服务」时保存。取消勾选只用本次输入，不删除旧密钥。",
                "Start service saves your key. Uncheck to use a typed key once without deleting older keys.",
            )
        } else {
            tr("启动仅运行本地服务。", "Start only runs the local service.")
        });
    }
    fn remember_checked(&self) -> bool {
        self.selected().cloud() && unsafe { SendMessageW(self.child(REMEMBER), BM_GETCHECK, None, None).0 == 1 }
    }
    fn persist(&self) -> bool {
        self.path.as_ref().is_some_and(|p| self.prefs.save(p).is_ok())
    }
    fn setup_controls(&self) {
        let running = self.worker.is_some();
        let current = self.selected();
        let available = self.worker.as_ref().is_some_and(Service::ready);
        let mode = if self.editor.busy() {
            tr("正在起草", "Drafting")
        } else if available && self.confirmed {
            tr("模型已回复", "Model responded")
        } else if available {
            tr("写作服务已启动", "Writer running")
        } else if running {
            tr("正在启动", "Starting")
        } else {
            tr("离线编辑", "Offline editing")
        };
        let caption = if self.desktop.open {
            if running {
                format!("{}  ·  {}", name(self.prefs.provider), tr("单窗口任务", "One window"))
            } else {
                tr(
                    "本地指令可直接使用，AI 模式需先启动服务",
                    "Local commands ready. Start a service for AI.",
                )
                .into()
            }
        } else if running {
            format!("{}   ·   {}", name(self.prefs.provider), mode)
        } else {
            mode.to_owned()
        };
        set(self.child(2), &caption);
        set(
            self.child(QUICK),
            if running {
                tr("已启动", "Running")
            } else {
                tr("启动服务", "Start service")
            },
        );
        set(
            self.child(SERVICE),
            if self.login.is_some() {
                tr("取消登录", "Cancel sign-in")
            } else if !running && current == Provider::ChatGPT {
                tr("登录 ChatGPT", "Sign in to ChatGPT")
            } else if running {
                tr("停止服务", "Stop service")
            } else {
                tr("启动服务", "Start service")
            },
        );
        unsafe {
            for (id, on) in [
                (QUICK, !running && self.voice.is_none() && self.login.is_none()),
                (PROVIDER, !running && self.login.is_none()),
                (MODEL, !running && current.endpoint().is_some()),
                (KEY, !running && current.cloud()),
                (REMEMBER, !running && current.cloud()),
                (FORGET, !running && current.cloud()),
            ] {
                let _ = EnableWindow(self.child(id), on);
            }
        }
        self.show_binding();
        self.update_float();
    }
    fn stop_service(&mut self) {
        self.editor.stop();
        self.pending = None;
        self.worker = None;
        self.active_key.clear();
        self.confirmed = false;
        self.tell(tr(
            "本机写作服务已停止。可切换平台或更换模型。",
            "Local writer stopped. Choose a provider or change the model.",
        ));
        self.status(tr("写作服务已停止。正文保留。", "Writer stopped. Document retained."));
        self.refresh();
    }
    fn quick_start(&mut self) {
        if self.worker.is_some() {
            return;
        }
        // Never store an unsubmitted provider or credential from a hidden form.
        if self.selected() != self.prefs.provider
            || text(self.child(MODEL)) != self.prefs.model
            || !text(self.child(KEY)).is_empty()
            || (self.prefs.provider.cloud() && (!self.prefs.remember || !self.remember_checked()))
        {
            self.page(true);
            self.tell(tr(
                "请先核对平台和密钥，再点启动服务。也可以选择离线示例。",
                "Check your provider and key, then start the service. You can also try the offline demo.",
            ));
            return;
        }
        self.launch();
        if self.worker.is_none() {
            self.page(true);
        }
    }
    fn launch(&mut self) {
        if self.worker.is_some() {
            self.stop_service();
            return;
        }
        if self.login.take().is_some() {
            self.tell(tr("已取消登录。", "Sign-in cancelled."));
            self.refresh();
            return;
        }
        if self.selected() == Provider::ChatGPT {
            if !ask(
                self.h,
                tr(
                    "如有需要，将从 OpenAI 下载并校验约 128 MB 的 Codex 组件，并打开浏览器登录。继续？",
                    "If needed, download the verified 128 MB Codex component from OpenAI and open the sign-in page?",
                ),
            ) {
                return;
            }
            match freefall_windows::portable::Login::begin() {
                Ok(job) => {
                    self.login = Some(job);
                    self.tell(tr(
                        "正在准备组件。若浏览器打开，请在里面完成登录。",
                        "Preparing Codex. Complete sign-in in your browser if prompted.",
                    ));
                }
                Err(_) => self.tell(tr(
                    "缺少内置服务，请完整解压含 brain 的软件包。",
                    "Missing runtime. Extract the full package including brain.",
                )),
            }
            self.refresh();
            return;
        }
        self.start_writer();
    }
    fn poll_login(&mut self) {
        let Some(code) = self.login.as_mut().and_then(|job| job.result()) else {
            return;
        };
        self.login = None;
        if code == 0 && self.selected() == Provider::ChatGPT && self.worker.is_none() {
            self.start_writer();
        } else {
            self.tell(if code == 6 {
                tr(
                    "组件下载或校验失败，请检查网络和磁盘后重试。",
                    "Download or verification failed. Check network and disk, then retry.",
                )
            } else {
                tr(
                    "登录未完成或已超时，请重新登录 ChatGPT。",
                    "Sign-in did not complete. Try again.",
                )
            });
        }
        self.refresh();
    }
    fn start_writer(&mut self) {
        let provider = self.selected();
        let model = text(self.child(MODEL)).trim().to_string();
        let typed = text(self.child(KEY));
        let remember = self.remember_checked();
        let needs_write = remember && !typed.trim().is_empty();
        let key = if remember && !needs_write && self.path.is_some() {
            let Ok(value) = vault::load(provider) else {
                self.tell(tr(
                    "没有可用的已保存密钥，请先填写。",
                    "No saved key found. Enter a key first.",
                ));
                return;
            };
            value
        } else {
            typed.trim().to_owned()
        };
        let setup = Setup {
            provider,
            model: model.clone(),
            key,
        };
        if let Err(e) = setup.validate() {
            self.tell(problem(e));
            return;
        }
        self.active_key.clone_from(&setup.key);
        let worker = match Service::start(setup) {
            Ok(value) => value,
            Err(e) => {
                self.active_key.clear();
                self.tell(problem(e));
                return;
            }
        };
        let remembered =
            remember && (!needs_write || (self.path.is_some() && vault::store(provider, &self.active_key).is_ok()));
        set(self.child(KEY), "");
        self.prefs.provider = provider;
        self.prefs.model = model;
        self.prefs.remember = remembered;
        self.float_note = None;
        self.worker = Some(worker);
        self.confirmed = false;
        // Persist the actual outcome even if the vault rejected a replacement.
        // Never silently reuse a stale key on the next quick start.
        let persisted = self.persist();
        self.save_warning = if remember && !remembered {
            unsafe {
                SendMessageW(self.child(REMEMBER), BM_SETCHECK, Some(WPARAM(0)), None);
            }
            Some(tr("密钥未能保存，仅这次可用。", "Could not save key. Session only."))
        } else if !persisted {
            Some(tr(
                "设置未能写入，下次请重新配置。",
                "Settings could not be saved. Configure them again next time.",
            ))
        } else {
            None
        };
        self.tell(tr("正在启动独立写作服务…", "Starting local writer…"));
        self.refresh();
    }
    fn forget(&mut self) {
        let p = self.selected();
        if self.worker.is_some() || !p.cloud() || self.path.is_none() {
            return;
        }
        if !ask(
            self.h,
            &format!(
                "{} · {}",
                name(p),
                tr(
                    "从 Windows 凭据管理器删除该平台在 Skydiving 中的密钥？",
                    "Remove the key stored by Skydiving for this provider?"
                )
            ),
        ) {
            return;
        }
        if vault::forget(p).is_err() {
            self.tell(tr("没有已存密钥或无法删除。", "Key absent or could not be removed."));
            return;
        }
        if self.prefs.provider == p {
            self.prefs.remember = false;
            let _ = self.persist();
        }
        self.reset_provider();
        self.tell(tr(
            "该平台已保存的密钥已删除。",
            "Stored key removed for this provider.",
        ));
    }

    fn stop(&mut self) {
        self.editor.stop();
        self.pending = None;
        self.confirmed = false;
        self.float_note = Some(tr("已停止 · 原文保留", "Stopped · text retained"));
        if self.worker.is_some() {
            self.worker = None;
            self.worker = Service::start(Setup {
                provider: self.prefs.provider,
                model: self.prefs.model.clone(),
                key: self.active_key.clone(),
            })
            .ok();
            if self.worker.is_none() {
                self.active_key.clear();
                self.tell(problem(Problem::Stopped));
            }
        }
        self.status(tr("起草已停止，原正文保留。", "Drafting stopped. Document retained."));
        self.refresh();
    }

    fn generate(&mut self) {
        if self.editor.busy() {
            self.stop();
            return;
        }
        if !self.worker.as_ref().is_some_and(Service::ready) {
            self.page(true);
            self.tell(if self.worker.is_none() {
                tr(
                    "选择平台和模型，点击启动服务。也可选离线示例。",
                    "Choose a provider and start the service, or try the offline demo.",
                )
            } else {
                problem(Problem::Busy)
            });
            return;
        }
        let instruction = text(self.child(REQUEST)).trim().to_owned();
        if instruction.is_empty() || instruction.chars().count() > 2000 {
            self.status(problem(Problem::Invalid));
            return;
        }
        let provider = self.prefs.provider;
        let detail = if provider == Provider::Sample {
            tr(
                "用离线模板替换当前正文？不调用模型。",
                "Replace this document with an offline template? No model call.",
            )
        } else {
            tr(
                "只提交上方的写作要求，成功后将替换编辑框里的正文。所选服务可能联网并收费，不会自动保存。继续？",
                "Submit only the request above? Success replaces your current document. Charges may apply. No automatic save.",
            )
        };
        if !ask(
            self.h,
            &format!("{}  {}\n\n{}", name(provider), self.prefs.model, detail),
        ) {
            return;
        }
        if text(self.child(REQUEST)).trim() != instruction {
            return;
        }
        self.submit(instruction);
    }
    fn submit(&mut self, instruction: String) {
        let Some(worker) = &mut self.worker else { return };
        let Some(ticket) = self.editor.start() else { return };
        if let Err(e) = worker.request(instruction) {
            self.editor.stop();
            self.status(problem(e));
            self.refresh();
            return;
        }
        self.float_note = None;
        self.pending = Some(ticket);
        self.status(tr("正在起草，按 Esc 可停止。", "Drafting. Press Esc to stop."));
        self.refresh();
    }

    fn collect(&mut self) {
        let Some(worker) = &mut self.worker else { return };
        match worker.poll() {
            Ok(None) => return,
            Err(e) => {
                self.stop_service();
                self.float_note = Some(tr("服务已中断", "Service interrupted"));
                self.status(problem(e));
                self.tell(problem(e));
            }
            Ok(Some(Event::Ready)) => {
                let info = if let Some(warning) = self.save_warning {
                    warning
                } else if self.prefs.remember {
                    tr(
                        "服务已启动，密钥已记住。下次直接点「启动服务」。",
                        "Service ready. Key saved. Next time just click Start service.",
                    )
                } else if self.prefs.provider.cloud() {
                    tr(
                        "服务已启动。密钥仅本次使用。",
                        "Service ready. Key is for this session only.",
                    )
                } else if self.prefs.provider == Provider::Sample {
                    tr(
                        "离线示例已启动。返回写作并输入一行要求，可查看模板效果。",
                        "Offline demo ready. Return to writing to try a template.",
                    )
                } else {
                    tr(
                        "本机服务已启动。返回写作后试一次起草，即可验证模型。更换配置请先停止服务。",
                        "Local writer running. Try a draft to verify your model. Stop to change settings.",
                    )
                };
                self.tell(info);
            }
            Ok(Some(Event::Draft(result))) => {
                if let Some(ticket) = self.pending.take() {
                    self.deliver(&ticket, result);
                }
            }
        }
        self.refresh();
    }

    fn deliver(&mut self, ticket: &Arc<AtomicBool>, result: Result<String, Problem>) {
        if !self.editor.accept(ticket) {
            return;
        }
        match result {
            Ok(body) => {
                let body = body.replace('\n', "\r\n");
                let edit = self.child(BODY);
                let before = text(edit);
                if set(edit, &body) && text(edit) == body {
                    self.last_body = body;
                    if self.folded {
                        self.float_note = Some(tr("有新正文可查看", "Draft ready"));
                    }
                    if self.prefs.provider != Provider::Sample {
                        self.confirmed = true;
                        self.tell(&format!(
                            "{} {}",
                            tr("本次服务已收到模型回复。", "Model responded during this session."),
                            self.save_warning.unwrap_or("")
                        ));
                    }
                    self.status(tr(
                        "正文已生成。请核对内容后再保存。",
                        "Draft ready. Review before saving.",
                    ));
                } else {
                    set(edit, &before);
                    self.status(tr("正文显示不完整，未保存。", "Incomplete draft. Nothing saved."));
                }
            }
            Err(e) => {
                self.confirmed = false;
                if self.folded {
                    self.float_note = Some(tr("未生成 · 查看原因", "No draft · see details"));
                }
                self.tell(problem(e));
                self.status(problem(e));
            }
        }
        self.refresh();
    }

    fn save(&mut self, open: bool, word: bool) {
        let body = text(self.child(BODY));
        if self.editor.busy() || self.editor.needs_review() || self.editor.saved(&body) || !document::valid_text(&body)
        {
            return;
        }
        let path = match choose_file(self.h, word) {
            Ok(Some(p)) => p,
            Ok(None) => {
                self.status(tr("已取消，未写入。", "Cancelled. Nothing written."));
                return;
            }
            Err(()) => {
                self.status(tr(
                    "请选择本机磁盘的新文件，并保留原扩展名。",
                    "Choose a new local file and keep its extension.",
                ));
                return;
            }
        };
        self.save_reviewed(&path, &body, open, notepad);
    }

    fn save_reviewed(&mut self, path: &Path, body: &str, open: bool, launch: impl FnOnce(&Path) -> bool) {
        if text(self.child(BODY)) != body {
            self.status(tr("正文已变更，请重新核对。", "The document changed. Review it again."));
            return;
        }
        let message = match self.editor.save(path, body, open, launch) {
            Ok(Receipt::Verified) => tr("已保存并逐字核对。", "Saved and verified."),
            Ok(Receipt::LaunchRequested) => tr(
                "已保存并核对，已请求记事本打开文件。",
                "Saved and verified. Notepad was asked to open the file.",
            ),
            Ok(Receipt::LaunchFailed) => tr(
                "文件已保存并核对。记事本未启动，请手动打开。",
                "Saved and verified. Notepad did not start. Open the file manually.",
            ),
            Err(SaveError::AlreadyExists) => tr(
                "同名文件已存在，未覆盖。请换一个名字。",
                "This file exists. Choose a different name.",
            ),
            Err(SaveError::Uncertain) => tr(
                "无法核对结果。请先检查所选文件，已暂停再次保存。",
                "Write unverified. Check the selected file before starting a new document.",
            ),
            Err(_) => tr(
                "无法新建文件，请检查路径和权限。",
                "Cannot create this file. Check the folder and permissions.",
            ),
        };
        self.status(message);
        self.refresh();
    }

    fn can_discard(&self) -> bool {
        let body = text(self.child(BODY));
        if self.editor.needs_review() {
            return ask(
                self.h,
                tr(
                    "上次写入未能核对。已检查目标文件并放弃当前正文？",
                    "Write unverified. Have you checked the file and want to discard this text?",
                ),
            );
        }
        if self.editor.busy()
            || (!body.is_empty() && !self.editor.saved(&body))
            || !text(self.child(REQUEST)).is_empty()
            || self.has_lane_drafts()
        {
            return ask(
                self.h,
                tr(
                    "放弃窗口中的要求和未保存的内容？",
                    "Discard the request and unsaved content in this window?",
                ),
            );
        }
        true
    }

    fn cancel_current(&mut self) {
        if self.scope.open {
            self.cancel_scope();
        } else if self.steer_voice.is_some() || self.reply_voice.is_some() {
            self.end_desktop();
        } else if self.voice.is_some() {
            self.finish_voice(Err(Failure::Cancelled));
        } else if self.desktop.busy() {
            self.end_desktop();
        } else if self.editor.busy() {
            self.stop();
        }
    }
    fn action(&mut self, id: usize) {
        if self.scope.open && !matches!(id, FOLD | FLOAT_ACTION | FLOAT_OPEN | STOP) {
            return;
        }
        if self.desktop.parallel() && !matches!(id, STOP | FLOAT_ACTION | FLOAT_OPEN | FOLD | SETTINGS) {
            return;
        }
        if self.voice.is_some() || self.desktop.busy() {
            match id {
                STOP | FLOAT_ACTION => self.cancel_current(),
                FOLD => self.fold(true),
                FLOAT_OPEN => self.fold(false),
                _ => {}
            }
            return;
        }
        if !matches!(id, BIND | VBIND) && !matches!(id, KEY | MODEL | REQUEST | BODY) {
            self.recording = false;
        }
        match id {
            QUICK => self.quick_start(),
            FOLD => self.fold(true),
            FLOAT_ACTION if self.editor.busy() => self.stop(),
            FLOAT_OPEN | FLOAT_ACTION => self.fold(false),
            DESK if !self.settings && !self.editor.busy() => self.change_panel(),
            REFRESH if self.desktop.open => self.refresh_targets(),
            REVIEW | INSPECT | READ_TEXT | TRANSFER if self.desktop.open => self.start_desktop(id),
            RESULTS if self.desktop.open => self.preview_result(),
            FORGET_TEXT if self.desktop.open => {
                self.clear_results();
                self.status(tr("已清除本次读取。", "Results cleared."));
                self.refresh();
            }
            TO_BODY | SUMMARIZE if self.desktop.open => self.use_in_writer(id == SUMMARIZE),
            BIND | VBIND => {
                self.recording = !self.recording || self.binding_voice != (id == VBIND);
                self.binding_voice = id == VBIND;
                if self.recording {
                    unsafe {
                        let _ = SetFocus(Some(self.child(id)));
                    }
                    self.tell(tr(
                        "请按 Ctrl、Alt、Shift 中至少两个，加字母、数字或 F1–F11。Esc 取消。",
                        "Use two of Ctrl, Alt, Shift plus A–Z, 0–9 or F1–F11. Esc cancels.",
                    ));
                } else {
                    self.tell(tr("已取消更改。", "Cancelled."));
                }
                self.show_binding();
            }
            DISABLE | VDISABLE => {
                self.binding_voice = id == VDISABLE;
                self.bind(None);
            }
            AUTO_ACT => self.toggle_auto_actions(),
            FULL_AUTH => self.toggle_full_authority(),
            SETTINGS if self.desktop.open => {
                let launched = std::env::current_exe().and_then(|path| Command::new(path).arg("--practice").spawn());
                self.status(if launched.is_ok() {
                    tr(
                        "请返回这里点刷新窗口，选择 Skydiving 练习窗口。",
                        "Refresh the list and select Skydiving Practice.",
                    )
                } else {
                    tr("无法启动练习窗口。", "Could not launch practice.")
                });
            }
            TARGET if self.desktop.open => self.target_changed(),
            POLICY if self.desktop.open => self.policy_changed(),
            SETTINGS => self.page(!self.settings),
            REMEMBER if self.worker.is_none() && self.selected().cloud() => {
                self.prefs.session_only = !self.remember_checked();
                if self.prefs.session_only {
                    self.prefs.remember = false;
                }
                self.tell(if !self.persist() {
                    tr("未能保存选择，只对本次生效。", "Choice applies to this session only.")
                } else if self.prefs.session_only {
                    tr(
                        "仅本次使用，不读取或删除旧密钥。",
                        "Session only. Saved keys remain untouched.",
                    )
                } else {
                    tr("启动服务时记住密钥。", "Save the key when starting the service.")
                });
            }
            PROVIDER if self.worker.is_none() && self.login.is_none() => {
                self.reset_provider();
                self.refresh();
            }
            FORGET => self.forget(),
            SERVICE => self.launch(),
            GENERATE if !self.desktop.open => self.generate(),
            SAVE | OPEN | WORD => self.save(id == OPEN, id == WORD),
            CLEAR if !self.editor.busy() && self.can_discard() => {
                self.editor = Editor::default();
                self.last_body.clear();
                set(self.child(BODY), "");
                set(self.child(REQUEST), "");
                self.status(tr("可以开始新的文档。", "Ready for a new document."));
                self.refresh();
                unsafe {
                    let _ = SetFocus(Some(self.child(BODY)));
                }
            }
            REQUEST | BODY => {
                if id == BODY && !self.editor.busy() && !self.editor.needs_review() {
                    let body = text(self.child(BODY));
                    if body == self.last_body {
                        return;
                    }
                    self.last_body.clone_from(&body);
                    if body.is_empty() {
                        self.status(tr("请在正文框中输入文字。", "Write in the document field."));
                    } else if self.editor.saved(&body) {
                        self.status(tr("这份正文已经保存。", "This text was already saved."));
                    } else if !document::valid_text(&body) {
                        self.status(tr(
                            "正文需有可读内容，且不超过 32 000 字。",
                            "Enter readable text up to 32,000 characters.",
                        ));
                    } else {
                        self.status(tr("编辑中，尚未保存。", "Editing. Not saved yet."));
                    }
                }
                self.refresh();
            }
            _ => {}
        }
    }
}

/// Explicit offline pipe test. Never opens a microphone or a window.
pub fn check_speech() -> Result<(), ()> {
    use freefall_windows::speech;
    use std::io::{Read, Write};
    let mut bytes = Vec::new();
    std::io::stdin()
        .lock()
        .take((speech::RATE * 2 * speech::LIMIT + 1) as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| ())?;
    if !speech::audible(&bytes) {
        return Err(());
    }
    let result = voice::decode(bytes, &AtomicBool::new(false)).map_err(|_| ())?;
    std::io::stdout().lock().write_all(result.as_bytes()).map_err(|_| ())
}
fn reserve_instance(
    name: &str,
) -> windows::core::Result<Option<windows::core::Owned<windows::Win32::Foundation::HANDLE>>> {
    use windows::Win32::Foundation::{ERROR_ALREADY_EXISTS, GetLastError};
    use windows::Win32::System::Threading::CreateMutexW;
    let name = wide(name);
    // SAFETY: OS duplicates the name. Each returned handle has one owner.
    // Only existence matters, no waiting or locking on the UI thread.
    unsafe {
        let handle = CreateMutexW(None, false, PCWSTR(name.as_ptr()))?;
        let existing = GetLastError() == ERROR_ALREADY_EXISTS;
        let guard = windows::core::Owned::new(handle);
        Ok((!existing).then_some(guard))
    }
}

pub fn run() -> windows::core::Result<()> {
    // Launching the GUI twice must not leave two stacked floating buttons.
    // Writer subprocesses, practice and offline checks never enter run().
    let instance = reserve_instance(r"Local\Skydiving.Writer.Main")?;
    if let Ok(existing) = unsafe { FindWindowW(Window::class(true), PCWSTR::null()) } {
        unsafe { PostMessageW(Some(existing), ACTION, WPARAM(FLOAT_OPEN), LPARAM(0))? };
        return Ok(());
    }
    // If the other instance is still creating its window, simply exit.
    let Some(_guard) = instance else { return Ok(()) };
    if unsafe { FindWindowW(w!("Skydiving.Writer"), PCWSTR::null()) }.is_ok() {
        let msg = wide(tr(
            "旧版 Skydiving 仍在运行。请保存工作并退出所有旧版，再打开新版。",
            "An older Skydiving is running. Save your work and exit all older copies before opening this one.",
        ));
        unsafe {
            let _ = MessageBoxW(None, PCWSTR(msg.as_ptr()), w!("Skydiving"), MB_OK | MB_ICONWARNING);
        }
        return Ok(());
    }
    let mut win = Window::new(Preferences::path(), false)?;
    // SAFETY: thread-owned window and initialized message storage. Application
    // actions run here, outside any window procedure or nested dialog loop.
    unsafe {
        if SetTimer(Some(win.h), 1, 120, None) == 0 {
            return Err(windows::core::Error::from_thread());
        }
        let main_key = win.register(win.prefs.shortcut, false);
        let voice_key = win.register(win.prefs.voice, true);
        if !main_key || !voice_key {
            win.tell(tr(
                "当前快捷键被占用，请设置其他组合。",
                "Shortcut unavailable. Choose another combination.",
            ));
        }
        win.fold(true);
        let mut msg = MSG::default();
        loop {
            let code = GetMessageW(&mut msg, None, 0, 0).0;
            if code < 0 {
                return Err(windows::core::Error::from_thread());
            }
            if code == 0 {
                break;
            }
            if msg.hwnd == win.h {
                match msg.message {
                    WM_HOTKEY => {
                        if let Some((_, key)) = win
                            .voice_binding
                            .current()
                            .filter(|(id, _)| id + 2 == msg.wParam.0 as i32)
                        {
                            if win.recording {
                                win.recording = false;
                                win.show_binding();
                                win.tell(tr("这个组合已用于说话。", "These keys are used for speech."));
                            } else {
                                win.begin_voice(Trigger::Chord(key));
                            }
                        } else if win.binding.current().is_some_and(|(id, _)| id == msg.wParam.0 as i32) {
                            if win.recording {
                                win.recording = false;
                                win.show_binding();
                                win.tell(tr("当前快捷键已生效。", "This shortcut is already active."));
                            } else {
                                win.fold(!win.folded);
                            }
                        }
                        continue;
                    }
                    ACTION => {
                        match msg.wParam.0 {
                            caption::CANCEL | caption::EDIT => win.caption_action(msg.wParam.0, msg.lParam.0),
                            floating::FLOAT_TALK => win.begin_voice(Trigger::Button),
                            id if desk::steer::action(id) => win.steer_action(id, msg.lParam.0),
                            id if scope::action(id) => win.scope_action(id),
                            id if desk::lanes::actions(id) => win.lane_action(id, msg.lParam.0),
                            id => win.action(id),
                        }
                        continue;
                    }
                    EXIT => {
                        win.cancel_current();
                        if win.folded {
                            win.fold(false);
                        }
                        if win.can_discard() {
                            break;
                        }
                        continue;
                    }
                    RESIZE => {
                        win.layout();
                        if win.folded {
                            win.float.show(true);
                        }
                        continue;
                    }
                    WM_TIMER if msg.wParam.0 == desk::lanes::TIMER => {
                        win.collect_lanes();
                        continue;
                    }
                    WM_TIMER if msg.wParam.0 == 2 => {
                        win.collect_voice();
                        continue;
                    }
                    WM_TIMER => {
                        win.poll_login();
                        win.collect_voice();
                        win.collect_scope();
                        win.collect_desktop();
                        win.collect();
                        continue;
                    }
                    _ => {}
                }
            }
            if msg.hwnd == win.child(desk::steer::REPLY_TALK) && msg.message == WM_LBUTTONDOWN {
                win.begin_reply_voice();
                continue;
            }
            let talk = msg.hwnd == win.child(TALK)
                || (msg.hwnd == win.child(desk::steer::SPEAK) && win.steer_voice_ticket().is_some());
            if talk && msg.message == WM_LBUTTONDOWN {
                win.begin_voice(Trigger::Button);
                continue;
            }
            if talk && msg.message == WM_KEYDOWN && msg.wParam.0 == 32 {
                if msg.lParam.0 & (1 << 30) == 0 {
                    win.begin_voice(Trigger::Space);
                }
                continue;
            }
            if win.recording && matches!(msg.message, WM_KEYDOWN | WM_SYSKEYDOWN) {
                if msg.hwnd == win.child(if win.binding_voice { VBIND } else { BIND }) && win.settings && !win.folded {
                    if msg.lParam.0 & (1 << 30) == 0 {
                        win.record(msg.wParam.0 as u32);
                    }
                    continue;
                }
                win.recording = false;
                win.show_binding();
            }
            if msg.message == WM_KEYDOWN
                && msg.wParam.0 == VK_F8.0 as usize
                && msg.lParam.0 & (1 << 30) == 0
                && [VK_CONTROL, VK_MENU, VK_SHIFT]
                    .iter()
                    .all(|key| GetKeyState(key.0 as i32) >= 0)
                && win.steer_key()
            {
                continue;
            }
            if msg.wParam.0 == VK_ESCAPE.0 as usize {
                if msg.message == WM_KEYUP {
                    win.reply_escape(false);
                } else if msg.message == WM_KEYDOWN {
                    win.reply_escape(true);
                    continue;
                }
            }
            if !IsDialogMessageW(win.h, &msg).as_bool() {
                let _ = TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }
    }
    Ok(())
}

// Only our own hidden edit controls. No input simulation, no app search,
// no screenshot, real model, file picker, hotkey registration or Notepad.
pub fn check_controls(dir: &Path) -> Result<(), ()> {
    let test_name = format!(r"Local\Skydiving.Writer.Check.{}", std::process::id());
    let first = reserve_instance(&test_name).map_err(|_| ())?.ok_or(())?;
    if reserve_instance(&test_name).map_err(|_| ())?.is_some() {
        return Err(());
    }
    drop(first);
    if reserve_instance(&test_name).map_err(|_| ())?.is_none() {
        return Err(());
    }
    let mut win = Window::new(None, true).map_err(|_| ())?;
    practice::run(true).map_err(|_| ())?;
    win.caption.offline_check()?;
    if !win.float.title().contains("Skydiving") {
        return Err(());
    }
    win.float_note = Some("old voice failure");
    win.update_float();
    if !win
        .float
        .title()
        .contains(tr("快捷键冲突，点击设置", "Shortcut unavailable"))
    {
        return Err(());
    }
    win.float_note = None;
    // Simulated recognition, never open a real audio device in a check.
    win.caption.begin();
    win.voice = Some(
        Job::start(String::new(), |_, tx| {
            let _ = tx.send(freefall_windows::speech::Notice::Stage(
                freefall_windows::speech::Stage::Listening,
            ));
            let _ = tx.send(freefall_windows::speech::Notice::Partial("未确认的语音".into()));
            Ok("这个终稿被取消".into())
        })
        .map_err(|_| ())?,
    );
    let start = Instant::now();
    while !win
        .voice
        .as_ref()
        .is_some_and(|j| j.stage == freefall_windows::speech::Stage::Review)
    {
        if start.elapsed() > Duration::from_secs(2) {
            return Err(());
        }
        win.collect_voice();
        if !text(win.child(REQUEST)).is_empty() {
            return Err(());
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    win.cancel_current();
    if win.voice.is_some() || !text(win.child(REQUEST)).is_empty() {
        return Err(());
    }
    let fake = || Job::start(String::new(), |_, _| Ok("点击搜索按钮".into())).map_err(|_| ());
    win.voice = Some(fake()?);
    win.refresh();
    win.action(GENERATE);
    if win.worker.is_some() || unsafe { IsWindowEnabled(win.child(GENERATE)).as_bool() } {
        return Err(());
    }
    let now = Instant::now();
    while win.voice.is_some() {
        if now.elapsed() > Duration::from_secs(3) {
            return Err(());
        }
        win.collect_voice();
        std::thread::sleep(Duration::from_millis(4));
    }
    // The finished request ran at once, as if Generate were pressed: with no
    // service that only opens the service settings. Nothing is started.
    if text(win.child(REQUEST)) != "点击搜索按钮" || win.worker.is_some() || !win.settings {
        return Err(());
    }
    win.page(false);
    win.voice = Some(fake()?);
    set(win.child(REQUEST), "自己的修改");
    win.finish_voice(Ok("晚到的结果".into()));
    if text(win.child(REQUEST)) != "自己的修改" {
        return Err(());
    }
    win.voice = Some(fake()?);
    win.action(STOP);
    if win.voice.is_some() {
        return Err(());
    }
    // Test the panel with no enumeration or external automation.
    win.desktop.open = true;
    win.page(false);
    unsafe {
        let combo = win.child(POLICY);
        if SendMessageW(combo, CB_GETCOUNT, None, None).0 != 5 + isize::from(freefall_windows::portable::available())
            || IsWindowEnabled(win.child(PICTURE)).as_bool()
        {
            return Err(());
        }
        SendMessageW(combo, CB_SETCURSEL, Some(WPARAM(4)), None);
        win.action(POLICY);
        if IsWindowEnabled(win.child(PICTURE)).as_bool() || text(win.child(REVIEW)) != tr("开始任务", "Start task") {
            return Err(());
        }
        SendMessageW(combo, CB_SETCURSEL, Some(WPARAM(2)), None);
        win.action(POLICY);
        if !IsWindowEnabled(win.child(PICTURE)).as_bool() || text(win.child(REVIEW)) != tr("请求指引", "Guide") {
            return Err(());
        }
        SendMessageW(win.child(PICTURE), BM_SETCHECK, Some(WPARAM(1)), None);
        SendMessageW(combo, CB_SETCURSEL, Some(WPARAM(0)), None);
        win.action(POLICY);
        if SendMessageW(win.child(PICTURE), BM_GETCHECK, None, None).0 != 0 {
            return Err(());
        }
    }
    win.check_target_picker()?;
    win.check_guide_request()?;
    win.check_lanes()?;
    win.check_scope()?;
    win.check_steering()?;
    win.check_reply_voice()?;
    // Offline result picker: never enumerate or open external windows.
    {
        use freefall_windows::desktop::{Target, content::Row};
        let source = Target {
            window: 17,
            pid: 23,
            created: 5,
            title: "Source".into(),
            image: "example.exe".into(),
        };
        let values = vec![
            Row::new("text", "one".into(), "第一段".into()).ok_or(())?,
            Row::new("text", "two".into(), "第二段，点击发送".into()).ok_or(())?,
        ];
        let original_request = text(win.child(REQUEST));
        win.show_results(source, values);
        if !text(win.child(HELP)).contains("第一段") || !unsafe { IsWindowEnabled(win.child(TRANSFER)).as_bool() } {
            return Err(());
        }
        unsafe {
            SendMessageW(win.child(RESULTS), CB_SETCURSEL, Some(WPARAM(1)), None);
        }
        win.action(RESULTS);
        if !text(win.child(HELP)).contains("第二段，点击发送") || text(win.child(REQUEST)) != original_request {
            return Err(());
        }
        win.action(FORGET_TEXT);
        if !text(win.child(HELP)).is_empty()
            || win.desktop.has_results()
            || unsafe { IsWindowEnabled(win.child(TRANSFER)).as_bool() }
        {
            return Err(());
        }
        win.show_local_ocr("测试内容 · press #1");
        if !text(win.child(HELP)).contains("测试内容")
            || !win.desktop.has_reading()
            || win.desktop.has_results()
            || [TRANSFER, SUMMARIZE, TO_BODY]
                .iter()
                .any(|&id| unsafe { IsWindowEnabled(win.child(id)).as_bool() })
            || !unsafe { IsWindowEnabled(win.child(FORGET_TEXT)).as_bool() }
            || text(win.child(REQUEST)) != original_request
        {
            return Err(());
        }
        win.action(FORGET_TEXT);
        if win.desktop.has_reading() || !text(win.child(HELP)).is_empty() {
            return Err(());
        }
        win.action(READ_TEXT);
        if win.desktop.busy() {
            return Err(());
        }
    }
    win.action(REVIEW);
    if win.desktop.busy()
        || text(win.child(STATUS))
            != tr(
                "选择窗口或输入“打开记事本，然后输入「春游」”。",
                "Select a window or type “open Notepad then type Spring”.",
            )
    {
        return Err(());
    }
    win.action(DESK);
    if win.desktop.open || !text(win.child(REQUEST)).is_empty() {
        return Err(());
    }
    win.action(QUICK);
    if !win.settings
        || !win.remember_checked()
        || win.worker.is_some()
        || unsafe { SendMessageW(win.child(AUTO_ACT), BM_GETCHECK, None, None).0 != 0 }
        || unsafe { SendMessageW(win.child(FULL_AUTH), BM_GETCHECK, None, None).0 != 0 }
    {
        return Err(());
    }
    // Simulate folding settings without displaying the float or opening audio.
    if win.prepare_voice(|| true) {
        return Err(());
    }
    win.folded = true;
    if win.prepare_voice(|| false) || !win.settings || !win.prepare_voice(|| true) || win.settings {
        return Err(());
    }
    let mut routed = None;
    set(win.child(REQUEST), "");
    win.voice = Some(fake()?);
    win.complete_dictation_with(Ok("打开画图软件".into()), |w, cmd| {
        routed = Some((w.desktop.open, w.folded, w.settings, cmd, text(w.child(REQUEST))));
    });
    if routed != Some((true, false, false, REVIEW, "打开画图软件".into())) || win.voice.is_some() {
        return Err(());
    }
    win.change_panel();
    set(win.child(REQUEST), "");
    win.page(true);
    unsafe { SendMessageW(win.child(REMEMBER), BM_SETCHECK, Some(WPARAM(0)), None) };
    win.action(REMEMBER);
    for provider in [Provider::Ollama, Provider::OpenAI, Provider::DeepSeek] {
        let index = PROVIDERS.iter().position(|&p| p == provider).ok_or(())?;
        unsafe { SendMessageW(win.child(PROVIDER), CB_SETCURSEL, Some(WPARAM(index)), None) };
        win.action(PROVIDER);
        if win.selected() != provider || win.remember_checked() {
            return Err(());
        }
    }
    if win.remember_checked() {
        return Err(());
    }
    win.action(SERVICE);
    if win.worker.is_some() || text(win.child(NOTICE)) != problem(Problem::Key) {
        return Err(());
    }
    set(win.child(KEY), "synthetic-never-save");
    win.action(VBIND);
    if !win.recording || !win.binding_voice {
        return Err(());
    }
    win.record(VK_ESCAPE.0 as u32);
    win.action(BIND);
    if !win.recording {
        return Err(());
    }
    win.record(VK_ESCAPE.0 as u32);
    if win.recording || win.binding.current().is_some() {
        return Err(());
    }
    let sample = PROVIDERS.iter().position(|p| *p == Provider::Sample).ok_or(())?;
    unsafe {
        SendMessageW(win.child(PROVIDER), CB_SETCURSEL, Some(WPARAM(sample)), None);
    }
    win.action(PROVIDER);
    if !text(win.child(KEY)).is_empty() || unsafe { IsWindowEnabled(win.child(KEY)).as_bool() } {
        return Err(());
    }
    win.float_note = Some("old voice failure");
    win.action(SERVICE);
    if win.float_note.is_some() {
        return Err(());
    }
    let start = Instant::now();
    while !win.worker.as_ref().is_some_and(Service::ready) {
        win.collect();
        if win.worker.is_none() || start.elapsed() > Duration::from_secs(13) {
            return Err(());
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    win.action(SETTINGS);
    win.submit("示例 🌱".into());
    if !win.float.title().contains(tr("停止", "Stop")) {
        return Err(());
    }
    while win.editor.busy() {
        win.collect();
        if start.elapsed() > Duration::from_secs(16) {
            return Err(());
        }
        std::thread::sleep(Duration::from_millis(15));
    }
    let label = win.child(BODY);
    if win.float.title().contains(tr("停止", "Stop")) || !text(label).contains("示例 🌱") {
        return Err(());
    }
    let previous = text(label);
    win.submit("cancelled".into());
    win.action(FLOAT_ACTION);
    if win.editor.busy() || win.worker.is_none() || text(label) != previous {
        return Err(());
    }
    win.stop_service();
    win.action(QUICK);
    if win.worker.is_none() || win.settings {
        return Err(());
    }
    win.stop_service();
    let sample = "新文档\r\n第二行 · 你好 🌱";
    if !set(label, sample) || text(label) != sample {
        return Err(());
    }
    let enabled = |win: &Window, id| unsafe { IsWindowEnabled(win.child(id)).as_bool() };
    win.action(BODY);
    if !enabled(&win, SAVE) || !enabled(&win, OPEN) || enabled(&win, GENERATE) {
        return Err(());
    }
    let ticket = win.editor.start().ok_or(())?;
    win.refresh();
    if enabled(&win, SAVE) || enabled(&win, OPEN) || enabled(&win, BODY) || !enabled(&win, GENERATE) {
        return Err(());
    }
    win.action(GENERATE); // Stop while busy. No model or actual key input.
    win.deliver(&ticket, Ok("late".into()));
    if text(label) != sample {
        return Err(());
    }
    let next = win.editor.start().ok_or(())?;
    win.deliver(&next, Ok("测试\n草稿".into()));
    let draft = "测试\r\n草稿";
    let ready = text(win.child(STATUS));
    win.action(BODY);
    if text(label) != draft || win.editor.busy() || !enabled(&win, SAVE) || text(win.child(STATUS)) != ready {
        return Err(());
    }
    // Simulate a stale review and then a current review with a fake handoff.
    let path = dir.join("窗口核对.txt");
    win.save_reviewed(&path, sample, true, |_| false);
    if path.exists() {
        return Err(());
    }
    let mut handed_off = false;
    win.save_reviewed(&path, draft, true, |p| {
        handed_off = std::fs::read_to_string(p).is_ok_and(|s| s == draft);
        handed_off
    });
    if !handed_off || enabled(&win, SAVE) || enabled(&win, OPEN) {
        return Err(());
    }
    Ok(())
}
