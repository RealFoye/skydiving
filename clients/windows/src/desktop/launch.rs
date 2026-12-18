//! An explicit local "open" may name an installed app, never a command.
//! The shell, the model, page text and transfer contents are not launch sources.
mod shortcut;
#[cfg(windows)]
pub use shortcut::shortcut_path;

use super::{Issue, Target, clean, policy, route};
use std::time::{Duration, Instant};

#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Query {
    pub name: String,
    pub images: Vec<String>,
    pub system: Option<&'static str>,
}

impl Query {
    pub fn new(line: &str) -> Option<Self> {
        let request = route::parse(line)?;
        if !request.open || request.transfer.is_some() {
            return None;
        }
        let name = request.destination.to_ascii_lowercase();
        let system = route::launcher(&name);
        let stem = name.strip_suffix(".exe").unwrap_or(&name);
        if !plain_name(stem)
            || matches!(
                name.as_str(),
                "文档" | "表格" | "演示" | "browser" | "浏览器" | "练习窗口" | "practice"
            )
        {
            return None;
        }
        let images = match route::known_images(&name) {
            Some(names) => names.iter().map(|n| (*n).to_owned()).collect(),
            None => vec![format!("{stem}.exe")],
        };
        if images.iter().any(|n| !safe_image(n)) {
            return None;
        }
        Some(Self { name, images, system })
    }

    /// Look only at links whose own name is the exact requested name, an exact
    /// executable stem, or another explicit spelling of the very same alias.
    pub fn matches_link(&self, stem: &str) -> bool {
        !stem.is_empty()
            && stem.trim() == stem
            && (self.name.eq_ignore_ascii_case(stem)
                || self.images.iter().any(|i| i[..i.len() - 4].eq_ignore_ascii_case(stem))
                || route::known_images(stem).is_some_and(|images| images == self.images.as_slice()))
    }

    /// A shortcut with the right label but a different executable is a conflict.
    /// A registry key has the stronger requirement that its leaf must also match.
    pub fn check_path(&self, path: &str, registry_key: Option<&str>, roots: &[String]) -> Result<(), Issue> {
        let image = path.rsplit('\\').next().ok_or(Issue::Unavailable)?;
        if !local_path(path)
            || !roots.iter().any(|root| under(path, root))
            || !self.images.iter().any(|i| image.eq_ignore_ascii_case(i))
            || registry_key.is_some_and(|key| !image.eq_ignore_ascii_case(key))
        {
            return Err(Issue::Unavailable);
        }
        Ok(())
    }
}

fn plain_name(stem: &str) -> bool {
    !stem.is_empty()
        && stem.chars().count() <= 100
        && stem.starts_with(char::is_alphanumeric)
        && !stem.ends_with([' ', '.'])
        && !stem.contains(" -")
        && !stem.contains("--")
        && !stem.contains("..")
        && !stem.contains(".exe")
        && ![
            ".cmd", ".bat", ".ps1", ".lnk", ".url", ".com", ".vbs", ".scr", ".js", ".dll",
        ]
        .iter()
        .any(|suffix| stem.ends_with(suffix))
        && stem.chars().all(|c| c.is_alphanumeric() || " _-.".contains(c))
}

/// Also check the executable's original filename, so renaming a script host
/// does not make it eligible. Console images are rejected separately.
pub fn safe_image(image: &str) -> bool {
    let lower = image.to_ascii_lowercase();
    let Some(stem) = lower.strip_suffix(".exe") else {
        return false;
    };
    if !plain_name(stem) || policy::is_high_risk_label(image) {
        return false;
    }
    let key: String = stem.chars().filter(|c| c.is_alphabetic()).collect();
    !key.is_empty()
        && !matches!(
            key.as_str(),
            "cmd"
                | "command"
                | "conhost"
                | "openconsole"
                | "wt"
                | "windowsterminal"
                | "terminal"
                | "powershell"
                | "powershellise"
                | "pwsh"
                | "wscript"
                | "cscript"
                | "mshta"
                | "rundll"
                | "reg"
                | "regedit"
                | "regsvr"
                | "regasm"
                | "regsvcs"
                | "msiexec"
                | "installutil"
                | "explorer"
                | "systemsettings"
                | "control"
                | "mmc"
                | "wmic"
                | "msbuild"
                | "dotnet"
                | "taskmgr"
                | "runas"
                | "schtasks"
                | "shutdown"
                | "diskpart"
                | "wsl"
                | "wslhost"
                | "bash"
                | "gitbash"
                | "sh"
                | "zsh"
                | "fish"
                | "mintty"
                | "py"
                | "pyw"
                | "python"
                | "pythonw"
                | "pypy"
                | "ruby"
                | "rubyw"
                | "perl"
                | "php"
                | "phpwin"
                | "lua"
                | "java"
                | "javaw"
                | "jshell"
                | "node"
                | "nodejs"
                | "deno"
                | "bun"
                | "msdt"
                | "skydiving"
                | "speech"
                | "taskkill"
                | "certutil"
                | "bitsadmin"
                | "curl"
                | "wget"
                | "ssh"
                | "telnet"
                | "tclsh"
                | "wish"
                | "pythonwd"
                | "nu"
                | "wezterm"
                | "alacritty"
                | "conemu"
                | "hyper"
                | "ftp"
                | "msiexecproxy"
                | "js"
                | "jjs"
        )
        && ![
            "powershell",
            "pwsh",
            "python",
            "wtpreview",
            "windowsterminal",
            "scriptcs",
        ]
        .iter()
        .any(|prefix| key.starts_with(prefix))
        && !["unins", "setup", "installer", "updater", "autohotkey", "autoit"]
            .iter()
            .any(|part| key.contains(part))
}

/// Check before any filesystem access. Reject network/device paths, streams,
/// traversal, environment substitutions, 8.3 aliases and deceptive UI text.
pub fn local_path(path: &str) -> bool {
    let bytes = path.as_bytes();
    matches!(bytes, [b'a'..=b'z' | b'A'..=b'Z', b':', b'\\', ..])
        && path.encode_utf16().count() < 260
        && clean(path)
        && path[3..].split('\\').all(|part| {
            let name = part.split('.').next().unwrap_or("").trim_end().to_ascii_uppercase();
            !part.is_empty()
                && !part.starts_with([' ', '.'])
                && !part.ends_with([' ', '.'])
                && part.chars().all(|c| c.is_alphanumeric() || " _-.()".contains(c))
                && !matches!(name.as_str(), "CON" | "NUL" | "AUX" | "PRN")
                && !((name.starts_with("COM") || name.starts_with("LPT"))
                    && name.chars().count() == 4
                    && name.ends_with(|c: char| c.is_ascii_digit() || "¹²³".contains(c)))
        })
}

fn under(path: &str, root: &str) -> bool {
    path.get(..root.len())
        .is_some_and(|part| part.eq_ignore_ascii_case(root))
        && path.as_bytes().get(root.len()) == Some(&b'\\')
}

/// Ignore only identical candidates. Never rank conflicting installations,
/// prefer a registry hive, or fall back to whichever entry happened to load.
pub fn unique<T: PartialEq>(found: &mut Option<T>, next: T) -> Result<(), Issue> {
    match found {
        Some(prior) if prior != &next => Err(Issue::Ambiguous),
        Some(_) => Ok(()),
        None => {
            *found = Some(next);
            Ok(())
        }
    }
}

pub fn registry_path(value: &[u16]) -> Option<String> {
    let text = String::from_utf16(value.strip_suffix(&[0])?).ok()?;
    let path = if text.starts_with('"') {
        text.strip_prefix('"')?.strip_suffix('"')?
    } else {
        &text
    };
    local_path(path).then(|| path.to_owned())
}

/// PE32 or PE32+ Windows GUI, not a DLL or a console host. Check the bounded
/// header only. Signature trust and final path are checked by the OS adapter.
pub fn gui_image(data: &[u8]) -> bool {
    if !data.starts_with(b"MZ") || data.len() < 64 {
        return false;
    }
    let offset = u32::from_le_bytes(data[60..64].try_into().unwrap()) as usize;
    let Some(header) = data.get(offset..).filter(|h| h.len() >= 94) else {
        return false;
    };
    let word = |i| u16::from_le_bytes([header[i], header[i + 1]]);
    offset >= 64
        && header.starts_with(b"PE\0\0")
        && word(20) >= 70
        && word(22) & 0x2002 == 2
        && matches!(word(24), 0x10b | 0x20b)
        && word(24 + 68) == 2
}

/// One approval, one fresh lookup, one attempt. No approval lives in settings.
pub struct Consent<T> {
    reviewed: T,
    shown: Instant,
}
impl<T: Eq> Consent<T> {
    pub fn review(reviewed: T, shown: Instant, approved: bool) -> Result<Self, Issue> {
        if !approved || shown.elapsed() >= Duration::from_secs(60) {
            return Err(Issue::Stale);
        }
        Ok(Self { reviewed, shown })
    }
    pub fn commit<R>(
        self,
        fresh: &T,
        current: impl FnOnce() -> bool,
        spawn: impl FnOnce() -> Result<R, Issue>,
    ) -> Result<R, Issue> {
        if &self.reviewed != fresh || !current() || self.shown.elapsed() >= Duration::from_secs(60) {
            return Err(Issue::Stale);
        }
        spawn()
    }
}

/// A matching title or executable leaf alone cannot identify a launched app.
pub fn same_process(target: &Target, pid: u32, created: u64, expected_path: &str, actual_path: Option<&str>) -> bool {
    pid != 0
        && created != 0
        && target.pid == pid
        && target.created == created
        && actual_path.is_some_and(|s| s.eq_ignore_ascii_case(expected_path))
        && expected_path
            .rsplit('\\')
            .next()
            .is_some_and(|s| s.eq_ignore_ascii_case(&target.image))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_explicit_local_open_requests_can_reach_discovery() {
        for input in ["open Notepad", "请打开「记事本」", "打开计算器", "打开画图"] {
            assert!(Query::new(input).unwrap().system.is_some());
        }
        let word = Query::new("打开 Word，然后输入「-unsafe /x」").unwrap();
        assert_eq!(word.images, ["winword.exe"]);
        assert!(word.system.is_none());
        for input in [
            "切换到 Word",
            "switch to Chrome",
            "从「A」读取包含「春」的文字，填到「Word」",
            "open browser",
            "打开文档",
            "打开练习窗口",
            "打开终端",
            "打开「%LOCALAPPDATA%」",
            "open Chrome -private",
            "open Chrome --debug",
            "打开「C:\\Path\\app.exe」",
            "打开「\\\\server\\share\\app.exe」",
            "open explorer.exe",
            "打开「cmd /c evil」",
            "open browser.exe test",
            "open app.cmd",
            "open app.lnk",
            "open app.ps1",
            "open .",
            "open a..b",
            "open chrome.exe.exe",
            "open app.exe&calc",
            "open app\u{202e}exe",
        ] {
            assert!(Query::new(input).is_none(), "{input}");
        }
    }

    #[test]
    fn only_exact_shortcut_names_and_the_requested_product_match() {
        let roots = vec![r"C:\Program Files".to_string()];
        for (input, link, image) in [
            ("打开 Word", "Microsoft Word", "WINWORD.EXE"),
            ("打开 WPS文字", "WPS 文字", "wps.exe"),
            ("open excel", "Microsoft Excel", "EXCEL.EXE"),
            ("打开 PPT", "PowerPoint", "POWERPNT.EXE"),
            ("打开谷歌浏览器", "Google Chrome", "chrome.exe"),
            ("打开微信", "微信", "Weixin.exe"),
            ("open VS Code", "Visual Studio Code", "Code.exe"),
            ("open Invented Reader", "Invented Reader", "Invented Reader.exe"),
            ("打开阅读器", "阅读器", "阅读器.exe"),
        ] {
            let query = Query::new(input).unwrap();
            assert!(query.matches_link(link), "{input}");
            assert!(!query.matches_link(&format!("{link} Beta")));
            assert!(!query.matches_link(&format!(" {link}")));
            let path = format!(r"C:\Program Files\App\{image}");
            assert_eq!(query.check_path(&path, None, &roots), Ok(()));
            assert_eq!(query.check_path(&path, Some(image), &roots), Ok(()));
            assert!(query.check_path(&path, Some("Fake.exe"), &roots).is_err());
            assert!(
                query
                    .check_path(r"C:\Program Files\App\fake.exe", None, &roots)
                    .is_err()
            );
        }
        let word = Query::new("open Word").unwrap();
        assert!(!word.matches_link("WPS 文字"));
        assert!(word.check_path(r"C:\Program Files\App\wps.exe", None, &roots).is_err());
    }

    #[test]
    fn no_command_hosts_installer_or_interpreter_aliases() {
        for name in [
            "cmd",
            "POWERSHELL",
            "PwSh",
            "powershell_ise",
            "terminal",
            "WindowsTerminal",
            "mshta",
            "wscript",
            "cscript",
            "RegSvr32",
            "rundll32",
            "msiexec",
            "wmic",
            "mmc",
            "pythonw",
            "Python3.12",
            "py",
            "rubyw",
            "javaw",
            "wsl",
            "bash",
            "node",
            "AutoHotkey64",
            "PowerShellPreview",
            "pythonw_d",
            "OpenConsole",
            "WindowsTerminalPreview",
            "setup",
            "Unins000",
            "Uninstall",
            "卸载",
            "Skydiving",
        ] {
            assert!(Query::new(&format!("open {name}.exe")).is_none(), "{name}");
        }
    }

    #[test]
    fn registry_requires_one_terminated_path_no_arguments_or_extra_strings() {
        let reg = |s: &str| registry_path(&s.encode_utf16().collect::<Vec<_>>());
        let path = r"C:\Program Files\Office\winword.exe";
        assert_eq!(reg(&format!("\"{path}\"\0")).as_deref(), Some(path));
        assert_eq!(reg(&format!("{path}\0")).as_deref(), Some(path));
        for text in [
            path.to_string(),
            format!("\"{path}\" /safe\0"),
            format!("{path}\0tail\0"),
            format!("\"{path}\0"),
            format!("{path}\0\0"),
            "%ProgramFiles%\\Word.exe\0".into(),
        ] {
            assert!(reg(&text).is_none(), "{text:?}");
        }
        assert!(registry_path(&[0xd800, 0]).is_none());
    }

    #[test]
    fn block_unsafe_directories_devices_extensions_and_prefix_confusion() {
        let word = Query::new("open Word").unwrap();
        let roots = vec![r"C:\Program Files".to_owned()];
        for path in [
            r"C:\Program Files-old\App\winword.exe",
            r"C:\Program Files\..\App\winword.exe",
            r"C:\Program Files\.\App\winword.exe",
            r"C:\Program Files\CON\winword.exe",
            r"C:\Program Files\Lpt¹\winword.exe",
            r"C:\Program Files\App.\winword.exe",
            r"C:\Program Files\App \winword.exe",
            r"C:\Program Files\App\winword.exe:alt",
            r"C:\Program Files\App\winword.exe.lnk",
            r"C:\Program Files\App\winword.exe --foo",
            r"C:\Program Files\App~1\winword.exe",
            r"C:\Program Files\\App\winword.exe",
            r"\\?\C:\Program Files\App\winword.exe",
            r"\\server\share\winword.exe",
            r"D:\Temp\App\winword.exe",
            r"C:winword.exe",
            "C:\\Program Files\\App\u{200b}\\winword.exe",
        ] {
            assert!(word.check_path(path, None, &roots).is_err(), "{path}");
        }
    }

    #[test]
    fn two_installs_are_ambiguous_even_when_one_was_discovered_first() {
        let mut selected = None;
        let a = (r"C:\Program Files\Suite\Reader.exe", 1);
        assert_eq!(unique(&mut selected, a), Ok(()));
        assert_eq!(unique(&mut selected, a), Ok(()));
        assert_eq!(unique(&mut selected, (a.0, 2)), Err(Issue::Ambiguous));
        assert_eq!(unique(&mut selected, (r"D:\Apps\Reader.exe", 1)), Err(Issue::Ambiguous));
    }

    #[test]
    fn approval_is_bound_to_fresh_identity_focus_and_deadline_without_retry() {
        let shown = Instant::now();
        let reviewed = ("reader.exe", 42, 70);
        assert!(Consent::review(reviewed, shown, false).is_err());
        if let Some(old) = shown.checked_sub(Duration::from_secs(61)) {
            assert!(Consent::review(reviewed, old, true).is_err());
        }
        for (fresh, current) in [
            (("reader.exe", 42, 71), true),
            (("reader.exe", 41, 70), true),
            (("another.exe", 42, 70), true),
            (reviewed, false),
        ] {
            let ticket = Consent::review(reviewed, shown, true).unwrap();
            let result: Result<(), _> = ticket.commit(&fresh, || current, || panic!("stale launch"));
            assert_eq!(result, Err(Issue::Stale));
        }
        let mut attempts = 0;
        let ticket = Consent::review(reviewed, shown, true).unwrap();
        let result: Result<(), _> = ticket.commit(
            &reviewed,
            || true,
            || {
                attempts += 1;
                Err(Issue::Unconfirmed)
            },
        );
        assert_eq!(result, Err(Issue::Unconfirmed));
        assert_eq!(attempts, 1);
    }

    #[test]
    fn only_the_approved_process_owns_a_window() {
        let t = Target {
            window: 11,
            pid: 21,
            created: 31,
            title: "Reader".into(),
            image: "Reader.exe".into(),
        };
        let path = r"C:\Program Files\Reader\Reader.exe";
        assert!(same_process(&t, 21, 31, path, Some(path)));
        assert!(!same_process(&t, 22, 31, path, Some(path)));
        assert!(!same_process(&t, 21, 32, path, Some(path)));
        assert!(!same_process(&t, 21, 31, path, None));
        assert!(!same_process(&t, 21, 31, path, Some(r"C:\Temp\Reader.exe")));
        assert!(!same_process(
            &Target {
                image: "Fake.exe".into(),
                ..t
            },
            21,
            31,
            path,
            Some(path)
        ));
    }

    #[test]
    fn only_a_gui_pe_header_is_eligible() {
        let mut data = vec![0u8; 256];
        data[..2].copy_from_slice(b"MZ");
        data[60] = 64;
        data[64..68].copy_from_slice(b"PE\0\0");
        data[64 + 20] = 224;
        data[64 + 22] = 2;
        data[64 + 24] = 11;
        data[64 + 25] = 2;
        data[64 + 24 + 68] = 2;
        assert!(gui_image(&data));
        for len in 0..64 + 94 {
            assert!(!gui_image(&data[..len]));
        }
        for (index, byte) in [
            (0, 0),
            (60, 255),
            (64, 0),
            (64 + 20, 0),
            (64 + 23, 32),
            (64 + 24 + 68, 3),
        ] {
            let mut bad = data.clone();
            bad[index] = byte;
            assert!(!gui_image(&bad));
        }
    }
}
