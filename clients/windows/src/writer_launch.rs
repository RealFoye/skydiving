//! Desktop UI bridge for local discovery. Workers have no launch capability.
//! Dropping the panel's pending request drops the only possible approval.
use super::*;
use freefall_windows::win::launch::{Approval, Search, Started};

enum Stage {
    Looking {
        search: Search,
        approval: Option<Approval>,
        focus: u64,
    },
    Waiting {
        process: Started,
        sampled: Option<Instant>,
        last: Option<Target>,
        returned: bool,
    },
}

pub(super) struct Launch {
    line: String,
    choice: isize,
    since: Instant,
    stage: Stage,
}

pub(super) fn ask_active(win: &Window, question: &str) -> bool {
    let focus = APP_FOCUS_CHANGES.get();
    let shown = Instant::now();
    let q = wide(question);
    // SAFETY: the owner and strings outlive the dialog. Esc and closing it
    // both cancel, and merely pressing Enter cannot grant approval.
    unsafe {
        GetForegroundWindow() == win.h
            && MessageBoxW(
                Some(win.h),
                PCWSTR(q.as_ptr()),
                w!("Skydiving"),
                MB_YESNOCANCEL | MB_DEFBUTTON3 | MB_ICONQUESTION,
            ) == IDYES
            && shown.elapsed() < Duration::from_secs(60)
            && GetForegroundWindow() == win.h
            && APP_FOCUS_CHANGES.get() == focus
    }
}

fn resolve(name: &str) -> Result<Target, Issue> {
    let list: Vec<_> = probe::try_raw_windows()
        .ok_or(Issue::Unavailable)?
        .into_iter()
        .filter_map(identify)
        .collect();
    let index = route::resolve_app(&list, name)?;
    Ok(list[index].clone())
}

impl Launch {
    pub(super) fn submitted(&self) -> bool {
        matches!(self.stage, Stage::Waiting { .. })
    }

    pub(super) fn owns(&self, t: &Target) -> bool {
        matches!(&self.stage, Stage::Waiting { process, .. } if process.owns(t))
    }

    pub(super) fn unchanged(&self, line: &str, choice: isize) -> bool {
        line == self.line && choice == self.choice
    }

    fn current(&self, win: &Window) -> bool {
        let choice = unsafe { SendMessageW(win.child(POLICY), CB_GETCURSEL, None, None).0 };
        self.unchanged(&text(win.child(REQUEST)), choice)
    }

    /// Launch approval grants no access to the app. Bind any follow-up to
    /// this stable window before the usual local/action or model disclosure.
    pub(super) fn review_target(&self, win: &Window, t: &Target) -> bool {
        let Some(request) = route::parse(&self.line) else {
            return false;
        };
        self.current(win)
            && self.owns(t)
            && ask_active(
                win,
                &format!(
                    "{}\n\n{}\n\n{}",
                    tr(
                        "在刚打开的窗口继续这项任务？",
                        "Continue this task in the window just opened?"
                    ),
                    label(t),
                    request.task
                ),
            )
            && self.current(win)
            && resolve(&request.destination).as_ref() == Ok(t)
            && self.owns(t)
    }

    fn advance(&mut self, win: &Window) -> Result<Option<Target>, Issue> {
        if !self.current(win) || self.since.elapsed() >= LIMIT {
            return Err(Issue::Stale);
        }
        let route = route::parse(&self.line).ok_or(Issue::Stale)?;
        match &mut self.stage {
            Stage::Looking {
                search,
                approval,
                focus,
            } => {
                let active = || unsafe { GetForegroundWindow() == win.h && APP_FOCUS_CHANGES.get() == *focus };
                if !active() {
                    return Err(Issue::Stale);
                }
                let Some(candidate) = search.poll()? else {
                    return Ok(None);
                };
                if !matches!(resolve(&route.destination), Err(Issue::Missing)) || !active() {
                    return Err(Issue::Stale);
                }
                let Some(ticket) = approval.take() else {
                    let shown = Instant::now();
                    let question = format!(
                        "{}\n\n{}\n\n{}",
                        tr("仅本次启动以下应用？", "Start this application once?"),
                        candidate.path(),
                        if candidate.packaged() {
                            tr(
                                "请核对微软画图的商店包名。不会传入参数。",
                                "Check the Microsoft Paint package name. No arguments will be passed.",
                            )
                        } else {
                            tr(
                                "请核对完整路径。不会传入参数。启动后如需继续任务，将再次确认窗口。",
                                "Check the full path. No arguments will be passed. Review the window before continuing a task.",
                            )
                        }
                    );
                    let approved = ask_active(win, &question) && active();
                    *approval = Some(candidate.review(shown, approved)?);
                    *search = Search::start(&self.line)?;
                    self.since = Instant::now();
                    win.status(tr("正在重新核对安装位置…", "Rechecking the installation…"));
                    return Ok(None);
                };
                let process = ticket.start(candidate, || {
                    text(win.child(REQUEST)) == self.line
                        && unsafe { SendMessageW(win.child(POLICY), CB_GETCURSEL, None, None).0 == self.choice }
                        && active()
                })?;
                self.stage = Stage::Waiting {
                    process,
                    sampled: None,
                    last: None,
                    returned: false,
                };
                self.since = Instant::now();
                win.status(tr(
                    "正在等应用窗口。可点停止，不会重复启动。",
                    "Waiting for the window. Stop to cancel. No relaunch.",
                ));
                Ok(None)
            }
            Stage::Waiting {
                process,
                sampled,
                last,
                returned,
            } => {
                if sampled.is_some_and(|t| t.elapsed() < Duration::from_millis(250)) {
                    return Ok(None);
                }
                *sampled = Some(Instant::now());
                let now = match resolve(&route.destination) {
                    Ok(t) if process.owns(&t) => t,
                    Ok(t) if process.pending_focus(&t) => {
                        *last = None;
                        return Ok(None);
                    }
                    Err(Issue::Missing) => {
                        *last = None;
                        return Ok(None);
                    }
                    _ => return Err(Issue::Unconfirmed),
                };
                if last.as_ref() != Some(&now) {
                    *last = Some(now);
                    return Ok(None);
                }
                let front = unsafe { GetForegroundWindow() };
                if front == win.h || (front == probe::hwnd(now.window) && route.task.is_empty()) {
                    return Ok(Some(now));
                }
                if front != probe::hwnd(now.window) {
                    return Err(Issue::Stale);
                }
                // Only bring our own review back from this verified app, at
                // most once, and only if the same request contains a next step.
                if !*returned {
                    *returned = true;
                    unsafe {
                        let _ = SetForegroundWindow(win.h);
                    }
                }
                win.status(tr(
                    "窗口已打开，回到 Skydiving 继续核对。",
                    "Return to Skydiving to review the window.",
                ));
                Ok(None)
            }
        }
    }
}

impl Window {
    pub(super) fn launch_for(&mut self, line: String, choice: isize) {
        let Ok(search) = Search::start(&line) else {
            self.status(tr(
                "无法安全启动。请手动打开应用，再选择窗口。",
                "Open the app manually and select its window.",
            ));
            return;
        };
        self.desktop.launching = Some(Launch {
            line,
            choice,
            since: Instant::now(),
            stage: Stage::Looking {
                search,
                approval: None,
                focus: APP_FOCUS_CHANGES.get(),
            },
        });
        self.status(tr("正在本机核对应用…", "Checking the app locally…"));
        self.refresh();
    }

    pub(super) fn await_window(&mut self) {
        let Some(mut launch) = self.desktop.launching.take() else {
            return;
        };
        match launch.advance(self) {
            Ok(None) => self.desktop.launching = Some(launch),
            Ok(Some(target)) => {
                self.refresh();
                self.dispatch_request(REVIEW, Some((launch, target)));
            }
            Err(error) => {
                self.refresh();
                self.status(if launch.submitted() || error == Issue::Unconfirmed {
                    tr(
                        "应用可能已打开。未锁定唯一窗口，请手动选择。不会再次启动。",
                        "The app may be open. Select its window manually. No relaunch.",
                    )
                } else if error == Issue::Stale {
                    tr(
                        "启动已取消，或确认期间应用、窗口或焦点发生变化。",
                        "Launch cancelled, or the application, window or focus changed during review.",
                    )
                } else {
                    tr(
                        "没有找到唯一且可核验的应用。请手动打开后选择窗口。",
                        "Could not verify one matching application. Open it manually and select the window.",
                    )
                });
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_focus_loss_invalidates_the_previous_review_even_after_return() {
        let initial = APP_FOCUS_CHANGES.get();
        // Directly feed only the scalar deactivation branch, no real HWND or UI.
        super::super::proc(HWND::default(), WM_ACTIVATEAPP, WPARAM(0), LPARAM(0));
        assert_ne!(initial, APP_FOCUS_CHANGES.get());
    }
}
