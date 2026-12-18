//! Read only the local absolute LinkInfo record, never ask the shell to resolve
//! an ID list, locate a missing target, load an icon or run the shortcut.
//! MS-SHLLINK §§2.1–2.3. Unsupported representations fail closed.
use super::local_path;

fn u32_at(data: &[u8], offset: usize) -> Option<usize> {
    let bytes = data.get(offset..)?.get(..4)?;
    Some(u32::from_le_bytes(bytes.try_into().ok()?) as usize)
}

fn utf16z(bytes: &[u8]) -> Option<String> {
    let mut path = Vec::new();
    for unit in bytes.chunks_exact(2).take(260) {
        let c = u16::from_le_bytes([unit[0], unit[1]]);
        if c == 0 {
            return String::from_utf16(&path).ok();
        }
        path.push(c);
    }
    None
}

pub fn shortcut_path(bytes: &[u8], ansi: impl FnOnce(&[u8]) -> Option<String>) -> Option<String> {
    const CLASS: [u8; 16] = [1, 20, 2, 0, 0, 0, 0, 0, 192, 0, 0, 0, 0, 0, 0, 70];
    if u32_at(bytes, 0)? != 76 || bytes.get(4..20)? != CLASS {
        return None;
    }
    let flags = u32_at(bytes, 20)?;
    // Require LinkInfo. No command line, ForceNoLinkInfo, environment expansion,
    // separate VM, MSI advertisement, run-as, UNC, shim, chained or env target.
    const FORBIDDEN: usize = 0x20 | 0x100 | 0x200 | 0x400 | 0x1000 | 0x2000 | 0x10000 | 0x20000 | 0x800000 | 0x2000000;
    if flags & 2 == 0 || flags & FORBIDDEN != 0 {
        return None;
    }
    let mut rest = bytes.get(76..)?;
    if flags & 1 != 0 {
        let len = u16::from_le_bytes(rest.get(..2)?.try_into().ok()?) as usize;
        rest = rest.get(2 + len..)?;
    }
    let info = rest.get(..u32_at(rest, 0)?)?;
    let header = u32_at(info, 4)?;
    if (header != 28 && header != 36) || u32_at(info, 8)? != 1 || u32_at(info, 20)? != 0 {
        return None;
    }
    let field = |at| {
        let offset = u32_at(info, at)?;
        info.get(offset..).filter(|_| offset >= header)
    };
    let volume = field(12)?;
    let volume_size = u32_at(volume, 0)?;
    if !(17..=volume.len()).contains(&volume_size) || u32_at(volume, 4)? != 3 {
        return None;
    }
    // Only full paths with an empty common suffix. Never concatenate a relative
    // name, fall back to StringData or use the link's working directory.
    if field(24)?.first() != Some(&0) {
        return None;
    }
    let base = field(16)?;
    let end = base.iter().take(520).position(|&c| c == 0)?;
    let path = if header == 36 {
        if !utf16z(field(32)?)?.is_empty() {
            return None;
        }
        let unicode = utf16z(field(28)?)?;
        if ansi(&base[..end]).is_some_and(|s| local_path(&s) && !s.eq_ignore_ascii_case(&unicode)) {
            return None;
        }
        unicode
    } else {
        ansi(&base[..end])?
    };
    local_path(&path).then_some(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn put(data: &mut [u8], at: usize, value: usize) {
        data[at..at + 4].copy_from_slice(&(value as u32).to_le_bytes());
    }

    /// A synthetic ShellLinkHeader, short IDList and fixed-drive LinkInfo.
    fn link(path: &str, unicode: bool) -> Vec<u8> {
        let mut data = vec![0u8; 80];
        put(&mut data, 0, 76);
        data[4..20].copy_from_slice(&[1, 20, 2, 0, 0, 0, 0, 0, 192, 0, 0, 0, 0, 0, 0, 70]);
        put(&mut data, 20, 0x80083);
        data[76] = 2;
        let header = if unicode { 36 } else { 28 };
        let base = header + 17;
        let mut info = vec![0; base];
        put(&mut info, 4, header);
        put(&mut info, 8, 1);
        put(&mut info, 12, header);
        put(&mut info, 16, base);
        put(&mut info, header, 17);
        put(&mut info, header + 4, 3);
        put(&mut info, header + 12, 16);
        info.extend(path.as_bytes());
        info.extend([0, 0]);
        put(&mut info, 24, base + path.len() + 1);
        if unicode {
            let wide = info.len();
            put(&mut info, 28, wide);
            info.extend(path.encode_utf16().flat_map(u16::to_le_bytes));
            info.extend([0, 0, 0, 0]);
            let suffix = info.len() - 2;
            put(&mut info, 32, suffix);
        }
        let size = info.len();
        put(&mut info, 0, size);
        data.extend(info);
        data
    }

    fn read(bytes: &[u8]) -> Option<String> {
        shortcut_path(bytes, |s| std::str::from_utf8(s).ok().map(String::from))
    }

    #[test]
    fn local_shortcuts_support_plain_and_unicode_paths_without_resolving() {
        for (path, unicode) in [(r"C:\Apps\Reader.exe", false), (r"D:\应用\阅读器.exe", true)] {
            let data = link(path, unicode);
            assert_eq!(read(&data).as_deref(), Some(path));
            for i in 0..data.len() {
                assert!(read(&data[..i]).is_none(), "{i}");
            }
        }
    }

    #[test]
    fn reject_arguments_and_unsafe_flags_even_on_matching_shortcuts() {
        for flag in [
            0x20, 0x100, 0x200, 0x400, 0x1000, 0x2000, 0x10000, 0x20000, 0x800000, 0x2000000,
        ] {
            let mut data = link(r"C:\Apps\Reader.exe", false);
            put(&mut data, 20, 3 | flag);
            assert!(read(&data).is_none(), "{flag}");
        }
        for path in [
            r"\\host\app.exe",
            r"app.exe",
            r"%APPDATA%\app.exe",
            r"C:\a\..\a.exe",
            r"C:\b.exe /q",
        ] {
            assert!(read(&link(path, false)).is_none(), "{path}");
        }
    }

    #[test]
    fn disagreeing_unicode_and_local_paths_are_ambiguous() {
        let mut data = link(r"C:\Apps\Reader.exe", true);
        data[80 + 36 + 17] = b'D';
        assert!(read(&data).is_none());
    }

    #[test]
    fn reject_damaged_offsets_remote_volumes_and_network_alternatives() {
        let original = link(r"C:\Apps\Reader.exe", true);
        for offset in [0, 4, 76, 80, 84, 88, 92, 96, 100, 104, 108, 112, 116, 120] {
            let mut data = original.clone();
            put(&mut data, offset, u32::MAX as usize);
            assert!(read(&data).is_none(), "{offset}");
        }
        let mut data = original;
        put(&mut data, 88, 3);
        assert!(read(&data).is_none());
    }
}
