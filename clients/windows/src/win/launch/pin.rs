//! Pin every directory against rename and the executable against both write
//! and deletion, from verification through CreateProcess. No reparse traversal.
use super::wide;
use crate::desktop::launch::{gui_image, local_path, safe_image};
use crate::winlist::filetime;
use std::fs::File;
use std::io::Read;
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
use std::os::windows::io::AsRawHandle;
use std::path::Path;
use windows::Win32::Foundation::{HANDLE, HWND};
use windows::Win32::Security::WinTrust::{
    WINTRUST_ACTION_GENERIC_VERIFY_V2, WINTRUST_DATA, WINTRUST_DATA_0, WINTRUST_FILE_INFO,
    WTD_CACHE_ONLY_URL_RETRIEVAL, WTD_CHOICE_FILE, WTD_UI_NONE, WinVerifyTrust,
};
use windows::Win32::Storage::FileSystem::{
    BY_HANDLE_FILE_INFORMATION, FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT,
    FILE_NAME_NORMALIZED, FILE_READ_ATTRIBUTES, FILE_SHARE_READ, FILE_SHARE_WRITE, GetDriveTypeW,
    GetFileInformationByHandle, GetFileVersionInfoSizeW, GetFileVersionInfoW, GetFinalPathNameByHandleW,
    VerQueryValueW,
};
use windows::core::PCWSTR;

pub(super) fn directory(dir: &Path) -> std::io::Result<File> {
    let file = File::options()
        .access_mode(FILE_READ_ATTRIBUTES.0)
        .custom_flags((FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS).0)
        .share_mode((FILE_SHARE_READ | FILE_SHARE_WRITE).0)
        .open(dir)?;
    let meta = file.metadata()?;
    if !meta.is_dir() || meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0 {
        return Err(std::io::ErrorKind::InvalidData.into());
    }
    Ok(file)
}

pub(super) fn parents(path: &Path) -> std::io::Result<Vec<File>> {
    let raw = path
        .to_str()
        .filter(|s| local_path(s))
        .ok_or(std::io::ErrorKind::InvalidData)?;
    // SAFETY: local_path verified a DOS drive prefix; never inspect UNC roots.
    if unsafe { GetDriveTypeW(PCWSTR(wide(&raw[..3]).as_ptr())) } != 3 {
        return Err(std::io::ErrorKind::InvalidData.into());
    }
    let mut dirs: Vec<_> = path.ancestors().skip(1).collect();
    dirs.reverse();
    dirs.into_iter().skip(1).map(directory).collect()
}

fn signed(path: PCWSTR, handle: HANDLE) -> bool {
    let mut file = WINTRUST_FILE_INFO {
        cbStruct: size_of::<WINTRUST_FILE_INFO>() as u32,
        pcwszFilePath: path,
        hFile: handle,
        ..Default::default()
    };
    let mut data = WINTRUST_DATA {
        cbStruct: size_of::<WINTRUST_DATA>() as u32,
        dwUIChoice: WTD_UI_NONE,
        dwUnionChoice: WTD_CHOICE_FILE,
        Anonymous: WINTRUST_DATA_0 { pFile: &mut file },
        dwProvFlags: WTD_CACHE_ONLY_URL_RETRIEVAL,
        ..Default::default()
    };
    let mut action = WINTRUST_ACTION_GENERIC_VERIFY_V2;
    // SAFETY: both structures, handle and path remain live for this synchronous
    // offline Authenticode check. State action IGNORE allocates no retained state.
    unsafe {
        WinVerifyTrust(
            HWND(-1isize as _),
            &mut action,
            (&mut data as *mut WINTRUST_DATA).cast(),
        ) == 0
    }
}

fn version_field<'a>(block: &'a [u16], field: &str, binary: bool) -> Option<&'a [u16]> {
    let mut value = std::ptr::null_mut();
    let mut length = 0;
    // SAFETY: block is an initialized version resource and field is NUL terminated.
    // Validate the returned offset and length before reading from the original slice.
    unsafe {
        VerQueryValueW(
            block.as_ptr().cast(),
            PCWSTR(wide(field).as_ptr()),
            &mut value,
            &mut length,
        )
        .ok()
        .ok()?;
    }
    let offset = (value as usize).checked_sub(block.as_ptr() as usize)?;
    if offset % 2 != 0 || (binary && length % 2 != 0) {
        return None;
    }
    let count = if binary { length / 2 } else { length };
    block.get(offset / 2..)?.get(..count as usize)
}

fn original_filename(path: PCWSTR, image: &str) -> Option<()> {
    // SAFETY: absolute, pinned file. Bounded output buffer sized by the version API.
    let size = unsafe { GetFileVersionInfoSizeW(path, None) };
    if !(1..=1024 * 1024).contains(&size) {
        return None;
    }
    let mut data = vec![0u16; (size as usize).div_ceil(2)];
    unsafe { GetFileVersionInfoW(path, None, size, data.as_mut_ptr().cast()) }.ok()?;
    let translations = version_field(&data, r"\VarFileInfo\Translation", true)?;
    if translations.is_empty() || translations.len() > 128 || translations.len() % 2 != 0 {
        return None;
    }
    for pair in translations.chunks_exact(2) {
        let field = format!(r"\StringFileInfo\{:04x}{:04x}\OriginalFilename", pair[0], pair[1]);
        let raw = version_field(&data, &field, false)?;
        let name = String::from_utf16(raw.strip_suffix(&[0])?).ok()?;
        if !name.eq_ignore_ascii_case(image) || !safe_image(&name) {
            return None;
        }
    }
    Some(())
}

#[derive(PartialEq, Eq)]
pub(super) struct Identity {
    pub path: String,
    volume: u32,
    index: u64,
    modified: u64,
    size: u64,
}

pub(super) struct Pin {
    _parents: Vec<File>,
    _file: File,
}

pub(super) fn open(path: &str, system: bool) -> Option<(Identity, Pin)> {
    let dirs = parents(Path::new(path)).ok()?;
    let file = File::options()
        .read(true)
        .share_mode(FILE_SHARE_READ.0)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT.0)
        .open(path)
        .ok()?;
    let handle = HANDLE(file.as_raw_handle());
    let mut buf = [0u16; 270];
    let mut info = BY_HANDLE_FILE_INFORMATION::default();
    // SAFETY: owned read handle and two bounded out parameters.
    let n = unsafe {
        GetFileInformationByHandle(handle, &mut info).ok()?;
        GetFinalPathNameByHandleW(handle, &mut buf, FILE_NAME_NORMALIZED)
    } as usize;
    if info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0 || !file.metadata().ok()?.is_file() {
        return None;
    }
    let final_path = String::from_utf16(buf.get(..n)?).ok()?;
    let canonical = final_path.strip_prefix(r"\\?\")?;
    if !canonical.eq_ignore_ascii_case(path) {
        return None;
    }
    if !system {
        let mut header = Vec::new();
        (&file).take(64 * 1024).read_to_end(&mut header).ok()?;
        let name = wide(canonical);
        let ptr = PCWSTR(name.as_ptr());
        if !gui_image(&header) || !signed(ptr, handle) {
            return None;
        }
        original_filename(ptr, canonical.rsplit('\\').next()?)?;
    }
    let id = Identity {
        path: canonical.to_owned(),
        volume: info.dwVolumeSerialNumber,
        index: filetime(info.nFileIndexLow, info.nFileIndexHigh),
        modified: filetime(info.ftLastWriteTime.dwLowDateTime, info.ftLastWriteTime.dwHighDateTime),
        size: filetime(info.nFileSizeLow, info.nFileSizeHigh),
    };
    (id.index != 0).then_some((
        id,
        Pin {
            _parents: dirs,
            _file: file,
        },
    ))
}
