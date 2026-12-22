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
use windows::Win32::Storage::Packaging::Appx::{GetPackageFamilyName, GetPackageFullName};
use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx, CoUninitialize};
use windows::Win32::System::SystemInformation::GetSystemTimeAsFileTime;
use windows::Win32::System::Threading::{OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION};
use windows::core::{PCWSTR, PWSTR, w};

// Windows 11 may have only the Microsoft Store registration, with no
// System32 stub. Never resolve a user-writable WindowsApps alias via PATH.
const PAINT_FAMILY: &str = "Microsoft.Paint_8wekyb3d8bbwe";

fn paint_package() -> Result<String, Issue> {
    use windows::Win32::Storage::Packaging::Appx::{FindPackagesByPackageFamily, PACKAGE_FILTER_HEAD};
    let mut names = [PWSTR::null(); 2];
    let mut buf = [0u16; 512];
    let mut count = names.len() as u32;
    let mut size = buf.len() as u32;
    // SAFETY: both output arrays live across the call. Only a unique head
    // package for this user may match. Never dereference OS-returned pointers.
    let status = unsafe {
        FindPackagesByPackageFamily(
            PCWSTR(wide(PAINT_FAMILY).as_ptr()),
            PACKAGE_FILTER_HEAD,
            &mut count,
            Some(names.as_mut_ptr()),
            &mut size,
            Some(PWSTR(buf.as_mut_ptr())),
            None,
        )
    };
    if status.is_err() || count != 1 || names[0].0 != buf.as_mut_ptr() {
        return Err(Issue::Unavailable);
    }
    let end = buf.iter().position(|&c| c == 0).ok_or(Issue::Unavailable)?;
    let name = String::from_utf16(&buf[..end]).map_err(|_| Issue::Unavailable)?;
    if !name.starts_with("Microsoft.Paint_") || !name.ends_with("_8wekyb3d8bbwe") {
        return Err(Issue::Unavailable);
    }
    Ok(name)
}

fn activate_paint() -> Result<u32, Issue> {
    use windows::Win32::System::Com::{CLSCTX_LOCAL_SERVER, CoCreateInstance};
    use windows::Win32::UI::Shell::{AO_NONE, ApplicationActivationManager, IApplicationActivationManager};
    // SAFETY: balanced COM initialization, fixed application identity, no
    // user-provided path, arguments or protocol. Never retry an activation.
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED)
            .ok()
            .map_err(|_| Issue::Unavailable)?;
        let result = CoCreateInstance::<_, IApplicationActivationManager>(
            &ApplicationActivationManager,
            None,
            CLSCTX_LOCAL_SERVER,
        )
        .and_then(|manager| {
            manager.ActivateApplication(w!("Microsoft.Paint_8wekyb3d8bbwe!App"), PCWSTR::null(), AO_NONE)
        });
        CoUninitialize();
        result.ok().filter(|&pid| pid != 0).ok_or(Issue::Unconfirmed)
    }
}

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
    launch: LaunchIdentity,
}

#[derive(PartialEq, Eq)]
enum LaunchIdentity {
    File(pin::Identity),
    Paint(String),
}

pub struct Candidate {
    id: Identity,
    _pin: Option<pin::Pin>,
}

impl PartialEq for Candidate {
    fn eq(&self, other: &Self) -> bool {
        self.id == other.id
    }
}

impl Candidate {
    fn fallback(query: Query, issue: Issue, package: impl FnOnce() -> Result<String, Issue>) -> Result<Self, Issue> {
        if query.system != Some("mspaint.exe") || !matches!(issue, Issue::Missing | Issue::Unavailable) {
            return Err(issue);
        }
        // A missing, unreadable or untrusted stub is never executed. Review
        // the independent Store identity instead, before any activation.
        Ok(Self {
            id: Identity {
                query,
                launch: LaunchIdentity::Paint(package()?),
            },
            _pin: None,
        })
    }

    pub fn packaged(&self) -> bool {
        matches!(self.id.launch, LaunchIdentity::Paint(_))
    }

    fn find(query: Query, live: &dyn Fn() -> bool) -> Result<Self, Issue> {
        let mut result = None;
        let paths = match source::paths(&query, live) {
            Ok(paths) => paths,
            Err(issue) if live() => return Self::fallback(query, issue, paint_package),
            Err(_) => return Err(Issue::Timeout),
        };
        for path in paths {
            if !live() {
                return Err(Issue::Timeout);
            }
            let Some((file, pin)) = pin::open(&path, query.system.is_some()) else {
                return if live() {
                    Self::fallback(query, Issue::Unavailable, paint_package)
                } else {
                    Err(Issue::Timeout)
                };
            };
            let id = Identity {
                query: query.clone(),
                launch: LaunchIdentity::File(file),
            };
            unique(&mut result, Self { id, _pin: Some(pin) })?;
        }
        if !live() {
            return Err(Issue::Timeout);
        }
        result.map_or_else(|| Self::fallback(query, Issue::Missing, paint_package), Ok)
    }

    /// Display only in the local confirmation, never in the session or logs.
    pub fn path(&self) -> &str {
        match &self.id.launch {
            LaunchIdentity::File(file) => &file.path,
            LaunchIdentity::Paint(package) => package,
        }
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

pub(crate) fn launch_direct(name: &str) -> Result<(), String> {
    let query = Query::new(&format!("open {name}")).ok_or_else(|| format!("bad_command: unsupported app {name}"))?;
    let since = Instant::now();
    let (tx, rx) = mpsc::channel();
    std::thread::Builder::new()
        .name("desktop-launch".into())
        .spawn(move || {
            let live = || since.elapsed() < Duration::from_secs(8);
            // SAFETY: dedicated STA thread for ShellLink and Store app activation;
            // never conflicts with the caller's MTA WinRT apartment.
            let res = unsafe {
                if CoInitializeEx(None, COINIT_APARTMENTTHREADED).is_ok() {
                    let out = Candidate::find(query, &live).and_then(|candidate| spawn_candidate(&candidate));
                    CoUninitialize();
                    out
                } else {
                    Err(Issue::Unavailable)
                }
            };
            let _ = tx.send(res);
        })
        .map_err(|_| "open_failed: could not start launcher thread".to_string())?;
    match rx.recv_timeout(Duration::from_secs(9)) {
        Ok(Ok(())) => Ok(()),
        Ok(Err(Issue::Missing)) => Err(format!("open_not_found: {name}")),
        Ok(Err(Issue::Ambiguous)) => Err(format!("open_failed: multiple matches for {name}")),
        Ok(Err(_)) | Err(_) => Err(format!("open_failed: could not launch {name}")),
    }
}

fn spawn_candidate(candidate: &Candidate) -> Result<(), Issue> {
    if let LaunchIdentity::Paint(package) = &candidate.id.launch {
        if paint_package()? != *package {
            return Err(Issue::Stale);
        }
        let _pid = activate_paint()?;
        return Ok(());
    }
    let path = Path::new(candidate.path());
    let parent = path.parent().ok_or(Issue::Unavailable)?;
    let _child = Command::new(path)
        .current_dir(parent)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| Issue::Unavailable)?;
    Ok(())
}

pub struct Approval(Consent<Identity>);

impl Approval {
    pub fn start(self, fresh: Candidate, current: impl FnOnce() -> bool) -> Result<Started, Issue> {
        self.0.commit(&fresh.id, current, || {
            if let LaunchIdentity::Paint(package) = &fresh.id.launch {
                if paint_package()? != *package {
                    return Err(Issue::Stale);
                }
                let now = unsafe { GetSystemTimeAsFileTime() };
                let pid = activate_paint()?;
                return Ok(Started::Paint(PaintActivation {
                    pid,
                    created: probe::start_time(pid),
                    since: filetime(now.dwLowDateTime, now.dwHighDateTime),
                    package: package.clone(),
                    bound: Default::default(),
                }));
            }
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
            Ok(Started::File {
                child,
                created,
                path,
                system,
                since: filetime(now.dwLowDateTime, now.dwHighDateTime),
            })
        })
    }
}

pub struct PaintActivation {
    pid: u32,
    created: Option<u64>,
    since: u64,
    package: String,
    bound: std::sync::OnceLock<(u32, u64)>,
}

impl PaintActivation {
    fn waiting_for_focus(&self, target: &Target, package: Option<&str>) -> bool {
        self.bound.get().is_none()
            && target.created < self.since
            && (target.pid != self.pid || self.created.is_none())
            && target.image.eq_ignore_ascii_case("mspaint.exe")
            && package == Some(self.package.as_str())
    }

    fn accepts(&self, target: &Target, package: Option<&str>, foreground: bool) -> bool {
        if !target.image.eq_ignore_ascii_case("mspaint.exe") || package != Some(self.package.as_str()) {
            return false;
        }
        let id = (target.pid, target.created);
        if let Some(bound) = self.bound.get() {
            return *bound == id;
        }
        // A broker may exit before we can inspect it. A forwarded window
        // must be new or actually foregrounded. Pin the accepted process
        // across both samples and the return to the review window.
        if target.pid == self.pid && self.created.is_some() {
            if self.created != Some(target.created) {
                return false;
            }
        } else if target.created < self.since && !foreground {
            return false;
        }
        *self.bound.get_or_init(|| id) == id
    }
}

pub enum Started {
    Paint(PaintActivation),
    File {
        child: Child,
        created: u64,
        path: String,
        system: Option<&'static str>,
        since: u64,
    },
}

impl Started {
    /// The first visible frame of a reactivated instance can precede
    /// foreground activation. Only wait within the existing launch timeout.
    pub fn pending_focus(&self, target: &Target) -> bool {
        matches!(self, Self::Paint(activation)
            if probe::start_time(target.pid) == Some(target.created)
            && activation.waiting_for_focus(target, package_name(target.pid, true).as_deref()))
    }

    pub fn owns(&self, target: &Target) -> bool {
        if probe::start_time(target.pid) != Some(target.created) {
            return false;
        }
        match self {
            Self::Paint(activation) => activation.accepts(
                target,
                package_name(target.pid, true).as_deref(),
                unsafe { windows::Win32::UI::WindowsAndMessaging::GetForegroundWindow() } == probe::hwnd(target.window),
            ),
            Self::File {
                child,
                created,
                path,
                system,
                since,
            } => {
                same_process(
                    target,
                    child.id(),
                    *created,
                    path,
                    probe::image_path(target.pid).as_deref(),
                ) || (system.is_some()
                    && target.created >= *since
                    && system_handoff(*system, target, package_name(target.pid, false).as_deref()))
            }
        }
    }
}

fn package_name(pid: u32, full: bool) -> Option<String> {
    let mut buf = [0u16; 512];
    let mut n = buf.len() as u32;
    // SAFETY: bounded output buffer, process query only, handle closed exactly once.
    unsafe {
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let out = Some(PWSTR(buf.as_mut_ptr()));
        let result = if full {
            GetPackageFullName(process, &mut n, out)
        } else {
            GetPackageFamilyName(process, &mut n, out)
        };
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
    fn only_paint_can_fall_back_before_launch() {
        let query = Query::new("打开画图软件。").unwrap();
        for issue in [Issue::Missing, Issue::Unavailable] {
            assert!(
                Candidate::fallback(query.clone(), issue, || Ok("paint".into()))
                    .unwrap()
                    .packaged()
            );
        }
        assert!(Candidate::fallback(query.clone(), Issue::Timeout, || panic!()).is_err());
        assert!(Candidate::fallback(query, Issue::Unavailable, || Err(Issue::Missing)).is_err());
        assert!(Candidate::fallback(Query::new("打开记事本").unwrap(), Issue::Unavailable, || panic!()).is_err());
    }

    #[test]
    fn paint_accepts_verified_handoffs_and_pins_the_first_owner() {
        let activation = |created| PaintActivation {
            pid: 2,
            created,
            since: 10,
            package: "paint-v1".into(),
            bound: Default::default(),
        };
        let mut t = Target {
            window: 1,
            pid: 2,
            created: 3,
            title: "A".into(),
            image: "mspaint.exe".into(),
        };
        let package = Some("paint-v1");
        assert!(activation(Some(3)).accepts(&t, package, false));
        assert!(!activation(Some(2)).accepts(&t, package, true));
        t.pid = 4;
        let old = activation(None);
        assert!(!old.accepts(&t, package, false));
        assert!(old.waiting_for_focus(&t, package));
        assert!(!old.waiting_for_focus(&t, Some("paint-v2")));
        assert!(!old.accepts(&t, Some("paint-v2"), true));
        assert!(!old.accepts(&t, None, true));
        assert!(old.accepts(&t, package, true));
        assert!(!old.waiting_for_focus(&t, package));
        assert!(old.accepts(&t, package, false));
        t.created = 11;
        assert!(!old.accepts(&t, package, true));
        assert!(activation(None).accepts(&t, package, false));
        assert!(activation(Some(10)).accepts(&t, package, false));
        t.image = "other.exe".into();
        assert!(!activation(None).accepts(&t, package, true));
    }

    #[test]
    #[ignore = "requires Windows with Store Paint and no System32 Paint launcher"]
    fn store_only_paint_discovery_without_activation() {
        let candidate = Candidate::find(Query::new("打开画图软件。").unwrap(), &|| true).unwrap();
        assert!(candidate.packaged());
        assert_eq!(candidate.path(), paint_package().unwrap());
    }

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
