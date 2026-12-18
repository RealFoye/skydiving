//! Installed-app discovery is local and read-only. Workers can return a
//! candidate, never launch it. Only a fresh result plus one reviewed consent
//! can start a process, synchronously on the requesting UI thread.
mod pin;
mod source;

use super::probe;
use crate::desktop::launch::{Consent, Query, same_process, unique};
use crate::desktop::{Issue, Target};
use crate::winlist::filetime;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, mpsc};
use std::time::{Duration, Instant};
use windows::Win32::Foundation::CloseHandle;
use windows::Win32::Storage::Packaging::Appx::GetPackageFamilyName;
use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx, CoUninitialize};
use windows::Win32::System::SystemInformation::GetSystemTimeAsFileTime;
use windows::Win32::System::Threading::{OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION};
use windows::core::PWSTR;

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(Some(0)).collect()
}

/// Only a process image already selected by the user. This does not
/// consult installed-app discovery, registry or any launch source.
pub(super) fn pinned_browser(target: &crate::desktop::Target) -> Option<impl Sized> {
    if !matches!(
        target.image.to_ascii_lowercase().as_str(),
        "chrome.exe" | "msedge.exe" | "firefox.exe"
    ) {
        return None;
    }
    let path = probe::image_path(target.pid)?;
    if !path.rsplit('\\').next()?.eq_ignore_ascii_case(&target.image) {
        return None;
    }
    let (_, file) = pin::open(&path, false)?;
    Some(file)
}

#[derive(PartialEq, Eq)]
struct Identity {
    query: Query,
    file: pin::Identity,
}

pub struct Candidate {
    id: Identity,
    _pin: pin::Pin,
}

impl PartialEq for Candidate {
    fn eq(&self, other: &Self) -> bool {
        self.id == other.id
    }
}

impl Candidate {
    fn find(query: Query, live: &dyn Fn() -> bool) -> Result<Self, Issue> {
        let mut result = None;
        for path in source::paths(&query, live)? {
            if !live() {
                return Err(Issue::Timeout);
            }
            let (file, pin) = pin::open(&path, query.system.is_some()).ok_or(Issue::Unavailable)?;
            let id = Identity {
                query: query.clone(),
                file,
            };
            unique(&mut result, Self { id, _pin: pin })?;
        }
        result.ok_or(Issue::Missing)
    }

    /// Display only in the local confirmation, never in the session or logs.
    pub fn path(&self) -> &str {
        &self.id.file.path
    }

    pub fn review(self, shown: Instant, approved: bool) -> Result<Approval, Issue> {
        Consent::review(self.id, shown, approved).map(Approval)
    }
}

pub struct Search {
    rx: mpsc::Receiver<Result<Candidate, Issue>>,
    stopped: Arc<AtomicBool>,
}

impl Search {
    pub fn start(line: &str) -> Result<Self, Issue> {
        let query = Query::new(line).ok_or(Issue::Unavailable)?;
        let (tx, rx) = mpsc::channel();
        let stopped = Arc::<AtomicBool>::default();
        let cancel = stopped.clone();
        let since = Instant::now();
        std::thread::Builder::new()
            .name("installed-app".into())
            .spawn(move || {
                let live = || !cancel.load(Ordering::Acquire) && since.elapsed() < Duration::from_secs(12);
                // SAFETY: this worker owns its COM apartment for the duration of
                // the known-folder calls. Only ordinary file handles leave it.
                let result = unsafe {
                    if CoInitializeEx(None, COINIT_APARTMENTTHREADED).is_ok() {
                        let result = Candidate::find(query, &live);
                        CoUninitialize();
                        result
                    } else {
                        Err(Issue::Unavailable)
                    }
                };
                if live() {
                    let _ = tx.send(result);
                }
            })
            .map_err(|_| Issue::Unavailable)?;
        Ok(Self { rx, stopped })
    }

    pub fn poll(&self) -> Result<Option<Candidate>, Issue> {
        match self.rx.try_recv() {
            Ok(result) => result.map(Some),
            Err(mpsc::TryRecvError::Empty) => Ok(None),
            Err(mpsc::TryRecvError::Disconnected) => Err(Issue::Timeout),
        }
    }
}

impl Drop for Search {
    fn drop(&mut self) {
        self.stopped.store(true, Ordering::Release);
    }
}

pub struct Approval(Consent<Identity>);

impl Approval {
    pub fn start(self, fresh: Candidate, current: impl FnOnce() -> bool) -> Result<Started, Issue> {
        self.0.commit(&fresh.id, current, || {
            // Use the exact pinned path, no shell, arguments, working directory
            // from a link, or PATH search. The pin lives through process creation.
            let path = Path::new(fresh.path());
            let parent = path.parent().ok_or(Issue::Unavailable)?;
            let now = unsafe { GetSystemTimeAsFileTime() };
            let child = Command::new(path)
                .current_dir(parent)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .map_err(|_| Issue::Unavailable)?;
            let created = probe::start_time(child.id()).unwrap_or(0);
            let system = fresh.id.query.system;
            let path = fresh.path().to_owned();
            if system.is_none()
                && (created == 0 || !probe::image_path(child.id()).is_some_and(|p| p.eq_ignore_ascii_case(&path)))
            {
                // A single-instance app can hand off to another process. Never
                // assume it owns the approved window or launch it a second time.
                return Err(Issue::Unconfirmed);
            }
            Ok(Started {
                child,
                created,
                path,
                system,
                since: filetime(now.dwLowDateTime, now.dwHighDateTime),
            })
        })
    }
}

pub struct Started {
    child: Child,
    created: u64,
    path: String,
    system: Option<&'static str>,
    since: u64,
}

impl Started {
    pub fn owns(&self, target: &Target) -> bool {
        if probe::start_time(target.pid) != Some(target.created) {
            return false;
        }
        let path = probe::image_path(target.pid);
        same_process(target, self.child.id(), self.created, &self.path, path.as_deref())
            || (self.system.is_some()
                && target.created >= self.since
                && system_handoff(self.system, target, package_family(target.pid).as_deref()))
    }
}

fn package_family(pid: u32) -> Option<String> {
    let mut buf = [0u16; 128];
    let mut n = buf.len() as u32;
    // SAFETY: bounded output buffer, process query only, handle closed exactly once.
    unsafe {
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let result = GetPackageFamilyName(process, &mut n, Some(PWSTR(buf.as_mut_ptr())));
        let _ = CloseHandle(process);
        result.ok().ok()?;
    }
    String::from_utf16(buf.get(..n as usize)?.strip_suffix(&[0])?).ok()
}

/// Windows 11's three fixed System32 launchers can hand off to a Microsoft
/// package. This does not extend to third-party installed-app lookups.
fn system_handoff(system: Option<&str>, target: &Target, family: Option<&str>) -> bool {
    matches!(
        (system, target.image.to_ascii_lowercase().as_str(), family),
        (
            Some("notepad.exe"),
            "notepad.exe",
            Some("Microsoft.WindowsNotepad_8wekyb3d8bbwe")
        ) | (
            Some("calc.exe"),
            "calculatorapp.exe",
            Some("Microsoft.WindowsCalculator_8wekyb3d8bbwe")
        ) | (
            Some("mspaint.exe"),
            "mspaint.exe",
            Some("Microsoft.Paint_8wekyb3d8bbwe" | "Microsoft.MSPaint_8wekyb3d8bbwe")
        )
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn packaged_handoff_is_exclusive_to_matching_system_programs() {
        for (system, image, family) in [
            ("notepad.exe", "Notepad.exe", "Microsoft.WindowsNotepad_8wekyb3d8bbwe"),
            (
                "calc.exe",
                "CalculatorApp.exe",
                "Microsoft.WindowsCalculator_8wekyb3d8bbwe",
            ),
            ("mspaint.exe", "mspaint.exe", "Microsoft.Paint_8wekyb3d8bbwe"),
        ] {
            let target = Target {
                window: 1,
                pid: 2,
                created: 3,
                title: "A".into(),
                image: image.into(),
            };
            assert!(system_handoff(Some(system), &target, Some(family)));
            assert!(!system_handoff(None, &target, Some(family)));
            assert!(!system_handoff(Some("chrome.exe"), &target, Some(family)));
            assert!(!system_handoff(Some(system), &target, None));
            assert!(!system_handoff(Some(system), &target, Some("Other_8wekyb3d8bbwe")));
            assert!(!system_handoff(
                Some(system),
                &Target {
                    image: "Fake.exe".into(),
                    ..target
                },
                Some(family)
            ));
        }
    }
}
