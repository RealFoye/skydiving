//! Native, single-use delivery. The worker receives only a question and a
//! correlation id. It cannot supply a path, URL or file-writing command.
use super::*;
use std::os::windows::fs::MetadataExt;
use windows::Win32::{
    Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT,
    System::Com::{CoCreateGuid, CoTaskMemFree},
    UI::Shell::{FOLDERID_Downloads, KF_FLAG_DONT_VERIFY, SHGetKnownFolderPath},
};

pub(super) fn nonce() -> Result<String, Issue> {
    // SAFETY: generates a fresh local identifier without user data.
    let id = unsafe { CoCreateGuid() }.map_err(|_| Issue::Unavailable)?;
    Ok(format!("{id:?}").replace('-', "").to_ascii_lowercase())
}

fn new_path(folder: &std::path::Path, id: &str, plain: bool) -> Result<PathBuf, Issue> {
    if id.len() != 32 || !id.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) {
        return Err(Issue::InvalidPlan);
    }
    let ext = if plain { "txt" } else { "docx" };
    let path = folder.join(format!("Skydiving-{id}.{ext}"));
    let raw = path.to_str().ok_or(Issue::FileUnverified)?;
    let valid = if plain {
        document::windows_text_path(raw)
    } else {
        document::windows_word_path(raw)
    };
    if !valid || unsafe { GetDriveTypeW(PCWSTR(wide(&raw[..3]).as_ptr())) } != 3 {
        return Err(Issue::FileUnverified);
    }
    for parent in folder.ancestors() {
        let meta = parent.symlink_metadata().map_err(|_| Issue::FileUnverified)?;
        if !meta.is_dir() || meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0 {
            return Err(Issue::FileUnverified);
        }
    }
    Ok(path)
}

fn downloads(id: &str, plain: bool) -> Result<PathBuf, Issue> {
    // SAFETY: query the current user's known folder, never create or redirect
    // it. Copy the owned COM string and release it before checking the path.
    let folder = unsafe {
        let p =
            SHGetKnownFolderPath(&FOLDERID_Downloads, KF_FLAG_DONT_VERIFY, None).map_err(|_| Issue::FileUnverified)?;
        let result = p.to_string();
        CoTaskMemFree(Some(p.0.cast()));
        result.map_err(|_| Issue::FileUnverified)?
    };
    new_path(std::path::Path::new(&folder), id, plain)
}

impl Request {
    fn citation_proof(&self, document: &CitedDocument, candidate: &str) -> Result<String, Issue> {
        self.valid()?;
        let ax = WinAx::single()?;
        let (page, text) = ax
            .citation(&self.t, || self.valid().is_ok())
            .ok_or(Issue::SourceMissing)?;
        let (answer, quote) = document.verified(candidate, &page, &text).ok_or(Issue::SourceMissing)?;
        self.valid()?;
        Ok(format!(
            "{}\r\n\r\n{}{answer}\r\n\r\n{}{quote}\r\n\r\n{}{page}",
            document.lookup,
            tr("答案　", "Answer  "),
            tr("页面原文　", "Source excerpt  "),
            tr("来源　", "Source  ")
        ))
    }

    pub(super) fn save_citation(&mut self, id: &str, candidate: &str) -> Outcome {
        let document = self.citation.take().ok_or(Issue::InvalidPlan)?;
        self.progress(tr(
            "正在本机核对公开网址及原文…",
            "Verifying the source and excerpt locally…",
        ))?;
        let body = self.citation_proof(&document, candidate)?;
        let path = downloads(id, document.plain)?;
        let filename = path.file_name().and_then(|n| n.to_str()).ok_or(Issue::FileUnverified)?;
        self.confirm(format!(
            "{}\n{filename}\n\n{body}",
            tr(
                "在「下载」中新建并核对文件",
                "Create and verify a new file in Downloads"
            )
        ))?;
        if self.citation_proof(&document, candidate)? != body || downloads(id, document.plain)? != path {
            return Err(Issue::SourceChanged);
        }
        self.commit()?;
        let _file = document::write_verified(&path, &body).map_err(|_| Issue::FileUnverified)?;
        self.gate.received()?;
        let message = format!(
            "{}{filename}",
            tr("已保存并读回「下载」中的 ", "Saved and verified in Downloads — ")
        );
        self.events
            .send(Event::Receipt(format!("{} · {message}", self.stamp())))
            .map_err(|_| Issue::Unconfirmed)?;
        Ok(message)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn new_path_uses_local_ids_and_never_overwrites() {
        let id = nonce().unwrap();
        assert_ne!(id, nonce().unwrap());
        let temp = std::env::temp_dir();
        assert!(new_path(&temp, "../escape", false).is_err());
        assert!(new_path(std::path::Path::new(r"\\bad\remote"), &id, true).is_err());
        for plain in [true, false] {
            let path = new_path(&temp, &id, plain).unwrap();
            assert_eq!(path.parent(), Some(temp.as_path()));
            let _file = document::write_verified(&path, "A new local document").unwrap();
            let before = std::fs::read(&path).unwrap();
            assert!(if plain {
                before == b"A new local document"
            } else {
                before.starts_with(b"PK")
            });
            assert!(document::write_verified(&path, "replacement").is_err());
            assert_eq!(before, std::fs::read(&path).unwrap());
            drop(_file);
            std::fs::remove_file(path).unwrap();
        }
    }
}
