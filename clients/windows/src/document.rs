//! State shared by the Windows writing window and its offline tests.
//! A model supplies plain text. Only explicit UI actions can choose a path,
//! claim a write and request Notepad. No active window or keyboard is used.

use std::fs::{File, OpenOptions};
use std::io::{self, Read, Seek, Write};
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

pub const MAX_BODY: usize = 32_000;

/// Windows edit controls return CRLF for one line break.
pub fn character_count(text: &str) -> usize {
    text.chars().count() - text.matches("\r\n").count()
}

pub fn valid_text(text: &str) -> bool {
    !text.trim().is_empty()
        && character_count(text) <= MAX_BODY
        && !text.chars().any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
}

/// Do not pass device paths, alternate streams, remote paths or ambiguous
/// filenames to a file writer or a shell. The Windows UI also checks drive type.
pub fn windows_word_path(value: &str) -> bool {
    value
        .get(value.len().saturating_sub(5)..)
        .is_some_and(|ext| ext.eq_ignore_ascii_case(".docx"))
        && windows_text_path(&format!("{}.txt", &value[..value.len() - 5]))
}

pub fn windows_text_path(value: &str) -> bool {
    let bytes = value.as_bytes();
    if !matches!(bytes, [b'a'..=b'z' | b'A'..=b'Z', b':', b'\\', ..]) {
        return false;
    }
    let rest = &value[3..];
    if rest.to_ascii_lowercase().strip_suffix(".txt").is_none()
        || rest.rsplit('\\').next().is_none_or(|name| name.len() <= 4)
    {
        return false;
    }
    rest.split('\\').all(|part| {
        let stem = part.split('.').next().unwrap_or("").trim_end().to_ascii_uppercase();
        !part.is_empty()
            && !part.ends_with([' ', '.'])
            && !part.chars().any(|c| c.is_control() || ":/\"<>|?*".contains(c))
            && !matches!(stem.as_str(), "CON" | "CONIN$" | "CONOUT$" | "NUL" | "AUX" | "PRN")
            && !((stem.starts_with("COM") || stem.starts_with("LPT"))
                && stem.chars().count() == 4
                && stem.ends_with(|c: char| c.is_ascii_digit() || "¹²³".contains(c)))
    })
}

#[derive(Debug, PartialEq, Eq)]
pub enum SaveError {
    Invalid,
    AlreadyExists,
    Unavailable,
    Uncertain,
    Duplicate,
    Busy,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Receipt {
    Verified,
    LaunchRequested,
    LaunchFailed,
}

fn compare(file: &mut File, body: &[u8]) -> io::Result<()> {
    file.rewind()?;
    let mut bytes = Vec::new();
    file.take(body.len() as u64 + 1).read_to_end(&mut bytes)?;
    if bytes == body {
        Ok(())
    } else {
        Err(io::Error::other("readback mismatch"))
    }
}

pub fn write_verified(path: &Path, body: &str) -> Result<File, SaveError> {
    if !valid_text(body) {
        return Err(SaveError::Invalid);
    }
    let zip;
    let bytes = if path.extension().is_some_and(|ext| ext.eq_ignore_ascii_case("docx")) {
        if body.contains(['\u{fffe}', '\u{ffff}']) {
            return Err(SaveError::Invalid);
        }
        zip = crate::docx::package(body);
        zip.as_slice()
    } else {
        body.as_bytes()
    };
    let mut options = OpenOptions::new();
    options.create_new(true).read(true).write(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        // No writer, rename or deletion between creation and verification.
        options.share_mode(1); // FILE_SHARE_READ
    }
    let mut file = options.open(path).map_err(|err| match err.kind() {
        io::ErrorKind::AlreadyExists => SaveError::AlreadyExists,
        _ => SaveError::Unavailable,
    })?;
    file.write_all(bytes)
        .and_then(|_| file.sync_all())
        .and_then(|_| compare(&mut file, bytes))
        .map_err(|_| SaveError::Uncertain)?;
    Ok(file)
}

#[derive(Default)]
pub struct Editor {
    active: Option<Arc<AtomicBool>>,
    // Retain exactly one in-memory receipt. Editing and then undoing should
    // not repeat the same write, even if opening Notepad failed.
    claimed: Option<String>,
    uncertain: bool,
}

impl Editor {
    pub fn busy(&self) -> bool {
        self.active.is_some()
    }

    pub fn start(&mut self) -> Option<Arc<AtomicBool>> {
        if self.busy() || self.uncertain {
            return None;
        }
        let ticket = Arc::new(AtomicBool::new(false));
        self.active = Some(ticket.clone());
        Some(ticket)
    }

    pub fn stop(&mut self) {
        if let Some(ticket) = self.active.take() {
            ticket.store(true, Ordering::Release);
        }
    }

    pub fn accept(&mut self, ticket: &Arc<AtomicBool>) -> bool {
        if !self.active.as_ref().is_some_and(|current| Arc::ptr_eq(current, ticket)) {
            return false;
        }
        self.active = None;
        !ticket.load(Ordering::Acquire)
    }

    pub fn needs_review(&self) -> bool {
        self.uncertain
    }

    pub fn saved(&self, text: &str) -> bool {
        self.claimed.as_deref() == Some(text) && !self.uncertain
    }

    pub fn save(
        &mut self,
        path: &Path,
        body: &str,
        open: bool,
        launch: impl FnOnce(&Path) -> bool,
    ) -> Result<Receipt, SaveError> {
        if self.busy() {
            return Err(SaveError::Busy);
        }
        if self.uncertain {
            return Err(SaveError::Uncertain);
        }
        if self.saved(body) {
            return Err(SaveError::Duplicate);
        }
        let file = match write_verified(path, body) {
            Ok(file) => file,
            Err(e) => {
                self.uncertain = e == SaveError::Uncertain;
                return Err(e);
            }
        };
        self.claimed = Some(body.to_owned());
        // Release our writer before Notepad opens the path. This is a launch
        // receipt, not a claim about the editor's window or displayed content.
        drop(file);
        if !open {
            return Ok(Receipt::Verified);
        }
        Ok(if launch(path) {
            Receipt::LaunchRequested
        } else {
            Receipt::LaunchFailed
        })
    }
}

impl Drop for Editor {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Isolated smoke check for the packaged EXE. No model, real editor, capture
/// or input. The caller must supply a NEW directory. Keep the receipt there.
pub fn offline_check(dir: &Path) -> Result<(), String> {
    std::fs::create_dir(dir).map_err(|_| "Choose a new self-test directory")?;
    let mut state = Editor::default();
    let old = state.start().ok_or("first request")?;
    state.stop();
    let next = state.start().ok_or("second request")?;
    if state.accept(&old) || !state.busy() || !state.accept(&next) {
        return Err("late result accepted".into());
    }
    let file = dir.join("核对记录.txt");
    let body = "第一行 · Skydiving\r\n第二行 🌱\r\nclick 20 30";
    let result = state.save(&file, body, true, |path| {
        std::fs::read_to_string(path).is_ok_and(|s| s == body)
    });
    if result != Ok(Receipt::LaunchRequested)
        || state.save(&file, body, true, |_| true) != Err(SaveError::Duplicate)
        || state.save(&file, "changed", false, |_| true) != Err(SaveError::AlreadyExists)
        || std::fs::read_to_string(&file).as_deref().ok() != Some(body)
    {
        return Err("write verification failed".into());
    }
    let docx = dir.join("练习.docx");
    write_verified(&docx, "春游 & <测试>\r\n\t第二行 🌱").map_err(|_| "docx")?;
    if !matches!(write_verified(&docx, "another"), Err(SaveError::AlreadyExists)) {
        return Err("docx overwrite".into());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp() -> std::path::PathBuf {
        use std::sync::atomic::AtomicUsize;
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let seq = NEXT.fetch_add(1, Ordering::Relaxed);
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!("skydiving-w11-{}-{stamp}-{seq}", std::process::id()))
    }

    #[test]
    fn one_windows_line_break_is_one_character() {
        let text = "文\r\n".repeat(MAX_BODY / 2);
        assert_eq!(character_count(&text), MAX_BODY);
        assert!(valid_text(&text));
        assert!(!valid_text(&(text + "a")));
    }

    #[test]
    fn ordinary_local_txt_only() {
        for valid in [
            r"C:\文档\新建笔记.txt",
            r"d:\list.1.TXT",
            r"C:\a b\something & more.txt",
        ] {
            assert!(windows_text_path(valid), "{valid}");
        }
        for bad in [
            r"relative.txt",
            r"\\server\share\a.txt",
            r"\\?\C:\a.txt",
            r"C:\a.exe",
            r"C:\a.txt:other.txt",
            r"C:\tmp\..\a.txt",
            r"C:\a.exe.txt.",
            r"C:\PRN.txt",
            r"C:\nul .txt",
            r"C:\COM1.txt",
            r"C:\foo\LPT².txt",
            r"C:\bad\.. \file.txt",
            r"C:\.txt",
            r"C:\a/b.txt",
        ] {
            assert!(!windows_text_path(bad), "{bad}");
        }
    }

    #[test]
    fn offline_smoke_is_repeat_safe() {
        let dir = temp();
        offline_check(&dir).unwrap();
        assert!(offline_check(&dir).is_err());
        assert!(windows_word_path(r"C:\测试\文档.DOCX"));
        for path in [
            r"C:\.docx",
            r"C:\nul.docx",
            r"C:\test.docm",
            r"C:\a.docx.exe",
            r"\\remote\share\x.docx",
        ] {
            assert!(!windows_word_path(path));
        }
        std::fs::remove_file(dir.join("练习.docx")).unwrap();
        std::fs::remove_file(dir.join("核对记录.txt")).unwrap();
        std::fs::remove_dir(dir).unwrap();
    }

    #[test]
    fn write_once_even_when_open_failed() {
        let path = temp();
        let mut state = Editor::default();
        let pending = state.start().unwrap();
        assert!(state.start().is_none());
        assert_eq!(state.save(&path, "hello", true, |_| panic!()), Err(SaveError::Busy));
        state.stop();
        assert!(pending.load(Ordering::Acquire));
        assert!(!state.accept(&pending));
        assert!(!path.exists());
        assert_eq!(
            state.save(&path, "hello", true, |p| {
                assert_eq!(p, path);
                false
            }),
            Ok(Receipt::LaunchFailed)
        );
        assert_eq!(
            state.save(&path, "hello", true, |_| panic!()),
            Err(SaveError::Duplicate)
        );
        assert_eq!(
            state.save(&path, "changed", true, |_| panic!()),
            Err(SaveError::AlreadyExists)
        );
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "hello");
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn invalid_or_empty_never_claims_a_file_and_save_only_never_launches() {
        let path = temp();
        let mut state = Editor::default();
        for s in ["  ", "a\0b", &"😀".repeat(MAX_BODY + 1)] {
            assert_eq!(state.save(&path, s, true, |_| panic!()), Err(SaveError::Invalid));
        }
        assert!(!path.exists());
        assert_eq!(
            state.save(&path, "一行\n二行", false, |_| panic!()),
            Ok(Receipt::Verified)
        );
        std::fs::remove_file(path).unwrap();
    }
}
