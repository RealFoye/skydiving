//! Search only the two standard Programs trees and exact App Paths keys.
//! No persistent inventory, shell resolution, environment expansion or PATH.
use super::{Issue, Query, pin, wide};
use crate::desktop::launch::{local_path, registry_path, shortcut_path};
use std::fs::{self, File};
use std::io::Read;
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;
use windows::Win32::Foundation::{ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND, ERROR_SUCCESS};
use windows::Win32::Globalization::{CP_ACP, MB_ERR_INVALID_CHARS, MultiByteToWideChar};
use windows::Win32::Storage::FileSystem::{FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_OPEN_REPARSE_POINT};
use windows::Win32::System::Com::CoTaskMemFree;
use windows::Win32::System::Registry::{
    HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, RRF_NOEXPAND, RRF_RT_REG_EXPAND_SZ, RRF_RT_REG_SZ, RRF_SUBKEY_WOW6432KEY,
    RRF_SUBKEY_WOW6464KEY, RegGetValueW,
};
use windows::Win32::System::SystemInformation::GetSystemDirectoryW;
use windows::Win32::UI::Shell::{
    FOLDERID_CommonPrograms, FOLDERID_LocalAppData, FOLDERID_ProgramFiles, FOLDERID_ProgramFilesX86, FOLDERID_Programs,
    FOLDERID_UserProgramFiles, KF_FLAG_DEFAULT_PATH, KF_FLAG_DONT_VERIFY, KF_FLAG_NOT_PARENT_RELATIVE,
    SHGetKnownFolderPath,
};
use windows::core::{GUID, PCWSTR};

fn known(id: &GUID) -> Result<String, Issue> {
    // SAFETY: no path creation or existence check. Copy the COM string and free
    // the allocation even when it contains invalid UTF-16.
    let name = unsafe {
        let flags = KF_FLAG_DONT_VERIFY | KF_FLAG_DEFAULT_PATH | KF_FLAG_NOT_PARENT_RELATIVE;
        let p = SHGetKnownFolderPath(id, flags, None).map_err(|_| Issue::Unavailable)?;
        let name = p.to_string();
        CoTaskMemFree(Some(p.0.cast()));
        name.map_err(|_| Issue::Unavailable)?
    };
    local_path(&name).then_some(name).ok_or(Issue::Unavailable)
}

fn app_paths(image: &str, mut accept: impl FnMut(&str) -> Result<(), Issue>) -> Result<(), Issue> {
    let key = wide(&format!(r"Software\Microsoft\Windows\CurrentVersion\App Paths\{image}"));
    for hive in [HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE] {
        for view in [RRF_SUBKEY_WOW6464KEY, RRF_SUBKEY_WOW6432KEY] {
            let mut value = [0u16; 264];
            let mut size = size_of_val(&value) as u32;
            // SAFETY: the query contains a single validated filename. Bounded
            // default value only, never Path, verbs, arguments or named values.
            let status = unsafe {
                RegGetValueW(
                    hive,
                    PCWSTR(key.as_ptr()),
                    PCWSTR::null(),
                    view | RRF_NOEXPAND | RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ,
                    None,
                    Some(value.as_mut_ptr().cast()),
                    Some(&mut size),
                )
            };
            match status {
                ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND => continue,
                ERROR_SUCCESS if size % 2 == 0 && size as usize <= size_of_val(&value) => {
                    let path = registry_path(&value[..size as usize / 2]).ok_or(Issue::Unavailable)?;
                    accept(&path)?;
                }
                _ => return Err(Issue::Unavailable),
            }
        }
    }
    Ok(())
}

fn decode_local(bytes: &[u8]) -> Option<String> {
    let mut result = [0u16; 260];
    // SAFETY: the projection passes the lengths of both bounded slices.
    let n = unsafe { MultiByteToWideChar(CP_ACP, MB_ERR_INVALID_CHARS, bytes, Some(&mut result)) };
    (n > 0).then(|| String::from_utf16(&result[..n as usize]).ok())?
}

fn read_link(path: &Path) -> Option<String> {
    const MAX_SIZE: u64 = 256 * 1024;
    let file = File::options()
        .read(true)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT.0)
        .open(path)
        .ok()?;
    let meta = file.metadata().ok()?;
    if !meta.is_file() || meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0 || meta.len() > MAX_SIZE {
        return None;
    }
    let mut bytes = Vec::new();
    file.take(MAX_SIZE + 1).read_to_end(&mut bytes).ok()?;
    if bytes.len() as u64 != meta.len() {
        return None;
    }
    shortcut_path(&bytes, decode_local)
}

struct Menu<'a> {
    query: &'a Query,
    budget: usize,
    live: &'a dyn Fn() -> bool,
    accept: &'a mut dyn FnMut(&str) -> Result<(), Issue>,
}

impl Menu<'_> {
    fn visit(&mut self, dir: &Path, depth: u8) -> Result<(), Issue> {
        if depth > 8 {
            return Err(Issue::Limit);
        }
        let _hold = match pin::directory(dir) {
            Ok(dir) => dir,
            Err(err) if depth == 0 && err.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(_) => return Err(Issue::Unavailable),
        };
        for item in fs::read_dir(dir).map_err(|_| Issue::Unavailable)? {
            self.budget = self.budget.checked_sub(1).ok_or(Issue::Limit)?;
            if !(self.live)() {
                return Err(Issue::Timeout);
            }
            let item = item.map_err(|_| Issue::Unavailable)?;
            let path = item.path();
            let meta = item.metadata().map_err(|_| Issue::Unavailable)?;
            let reparse = meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0;
            if meta.is_dir() && !reparse {
                self.visit(&path, depth + 1)?;
            } else if path.extension().is_some_and(|s| s.eq_ignore_ascii_case("lnk"))
                && path
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .is_some_and(|s| self.query.matches_link(s))
            {
                if reparse || !meta.is_file() {
                    return Err(Issue::Unavailable);
                }
                (self.accept)(&read_link(&path).ok_or(Issue::Unavailable)?)?;
            }
        }
        Ok(())
    }
}

pub(super) fn paths(query: &Query, live: &dyn Fn() -> bool) -> Result<Vec<String>, Issue> {
    if let Some(exe) = query.system {
        let mut buf = [0; 260];
        // SAFETY: bounded out buffer. No discovery or user-controlled path for fixed launchers.
        let n = unsafe { GetSystemDirectoryW(Some(&mut buf)) } as usize;
        if n == 0 || n >= buf.len() {
            return Err(Issue::Unavailable);
        }
        let dir = String::from_utf16(&buf[..n]).map_err(|_| Issue::Unavailable)?;
        return Ok(vec![format!(r"{dir}\{exe}")]);
    }
    let local = known(&FOLDERID_LocalAppData)?;
    let roots = [
        known(&FOLDERID_ProgramFiles)?,
        known(&FOLDERID_ProgramFilesX86)?,
        known(&FOLDERID_UserProgramFiles)?,
        format!(r"{local}\Google\Chrome\Application"),
        format!(r"{local}\Microsoft\Edge\Application"),
        format!(r"{local}\Kingsoft\WPS Office"),
    ];
    let mut paths = Vec::new();
    let mut add = |path: &str, key| {
        query.check_path(path, key, &roots)?;
        if !paths.iter().any(|prior| prior == path) {
            if paths.len() >= 16 {
                return Err(Issue::Ambiguous);
            }
            paths.push(path.to_owned());
        }
        Ok(())
    };
    for image in &query.images {
        app_paths(image, |path| add(path, Some(image)))?;
    }
    let mut menu = Menu {
        query,
        budget: 4096,
        live,
        accept: &mut |path| add(path, None),
    };
    for folder in [&FOLDERID_Programs, &FOLDERID_CommonPrograms] {
        let dir = known(folder)?;
        let dir = Path::new(&dir);
        // Never follow redirected menus. A missing per-user Programs tree
        // is legitimate, but incomplete scans of existing trees fail closed.
        let _parents = match pin::parents(dir) {
            Ok(dirs) => dirs,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => continue,
            Err(_) => return Err(Issue::Unavailable),
        };
        menu.visit(dir, 0)?;
    }
    Ok(paths)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use windows::Win32::System::Com::{
        CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED, CoCreateInstance, CoInitializeEx, CoUninitialize, IPersistFile,
    };
    use windows::Win32::UI::Shell::{IShellLinkW, ShellLink};
    use windows::core::{Interface, w};

    struct Fixture(PathBuf);
    impl Fixture {
        fn new() -> Self {
            let stamp = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let dir = std::env::temp_dir().join(format!("skydiving-launch-{}-{stamp}", std::process::id()));
            fs::create_dir(&dir).unwrap();
            let full = fs::canonicalize(dir).unwrap();
            let name = full.to_str().unwrap();
            Self(PathBuf::from(name.strip_prefix(r"\\?\").unwrap_or(name)))
        }

        fn app(&self) -> PathBuf {
            self.0.join("Reader.exe")
        }

        fn link(&self) -> PathBuf {
            self.0.join("Reader.lnk")
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_file(self.link());
            let _ = fs::remove_file(self.app());
            let _ = fs::remove_dir(&self.0);
        }
    }

    #[test]
    fn synthetic_windows_link_round_trip_and_argument_rejection() {
        let files = Fixture::new();
        fs::write(files.app(), b"synthetic data, not an executable").unwrap();
        let path = files.app();
        let app = wide(path.to_str().unwrap());
        let link = wide(files.link().to_str().unwrap());
        // SAFETY: serialize only a synthetic test link to the private temp
        // directory. Do not enumerate installed apps, resolve or run anything.
        unsafe {
            CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok().unwrap();
            {
                let shell: IShellLinkW = CoCreateInstance(&ShellLink, None, CLSCTX_INPROC_SERVER).unwrap();
                shell.SetPath(PCWSTR(app.as_ptr())).unwrap();
                let persist: IPersistFile = shell.cast().unwrap();
                persist.Save(PCWSTR(link.as_ptr()), false).unwrap();
                let mut found = Vec::new();
                let mut menu = Menu {
                    query: &Query::new("open Reader").unwrap(),
                    budget: 8,
                    live: &|| true,
                    accept: &mut |s| {
                        found.push(s.to_owned());
                        Ok(())
                    },
                };
                menu.visit(&files.0, 0).unwrap();
                assert_eq!(found.len(), 1);
                assert!(found[0].eq_ignore_ascii_case(path.to_str().unwrap()));
                shell.SetArguments(w!("--untrusted")).unwrap();
                persist.Save(PCWSTR(link.as_ptr()), false).unwrap();
                assert!(read_link(&files.link()).is_none());
            }
            CoUninitialize();
        }
    }

    #[test]
    fn pin_denies_concurrent_write_and_unsigned_data_is_not_an_installed_app() {
        let files = Fixture::new();
        let path = files.app();
        fs::write(&path, b"synthetic data").unwrap();
        let name = path.to_str().unwrap();
        assert!(pin::open(name, false).is_none());
        let (first, hold) = pin::open(name, true).unwrap();
        assert!(File::options().write(true).open(&path).is_err());
        let (second, other) = pin::open(name, true).unwrap();
        assert!(first == second);
        drop((hold, other));
        fs::write(&path, b"replacement with a different length").unwrap();
        let (changed, _hold) = pin::open(name, true).unwrap();
        assert!(first != changed);
    }

    #[test]
    fn menu_budget_and_cancellation_never_accept_a_partial_result() {
        let files = Fixture::new();
        fs::write(files.link(), b"broken").unwrap();
        let mut menu = Menu {
            query: &Query::new("open Reader").unwrap(),
            budget: 0,
            live: &|| true,
            accept: &mut |_| panic!("unexpected acceptance"),
        };
        assert_eq!(menu.visit(&files.0, 0), Err(Issue::Limit));
        menu.budget = 8;
        menu.live = &|| false;
        assert_eq!(menu.visit(&files.0, 0), Err(Issue::Timeout));
        menu.live = &|| true;
        assert_eq!(menu.visit(&files.0, 0), Err(Issue::Unavailable));
    }
}
