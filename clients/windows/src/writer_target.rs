//! An explicit choice after an ambiguous route can identify one existing
//! window. It is not a launch, a transfer or an authorization to act.
use super::*;

const CHOICE_LIFETIME: Duration = Duration::from_secs(60);

#[derive(Clone, PartialEq, Eq)]
struct Scope {
    line: String,
    mode: isize,
    pictures: bool,
    auto_actions: bool,
    full_authority: bool,
    owner: isize,
    focus: u64,
    edits: u64,
}

impl Scope {
    fn current(win: &Window) -> Option<Self> {
        if !win.desktop.open
            || win.desktop.parallel()
            || win.desktop.busy()
            || win.settings
            || win.recording
            || win.editor.busy()
            || win.scope.open
            || win.folded
            || win.voice.is_some()
            || unsafe { GetForegroundWindow() } != win.h
        {
            return None;
        }
        // The request, policy and picture checkbox are our own controls.
        Some(Self {
            line: text(win.child(REQUEST)),
            mode: unsafe { SendMessageW(win.child(POLICY), CB_GETCURSEL, None, None).0 },
            pictures: unsafe { SendMessageW(win.child(PICTURE), BM_GETCHECK, None, None).0 == 1 },
            auto_actions: win.prefs.auto_actions_v1,
            full_authority: win.prefs.full_authority_v1,
            owner: win.h.0 as isize,
            focus: APP_FOCUS_CHANGES.get(),
            edits: ROUTE_EDITS.get(),
        })
    }
}

pub(super) struct Choice {
    scope: Scope,
    offered: Instant,
    candidates: Vec<Target>,
    selected: Option<Target>,
}

// Keep the normal resolver's exact process and title rules. In particular,
// an app name mixed with a title-only lookalike must remain ambiguous.
fn candidates(line: &str, windows: &[Target]) -> Option<Vec<Target>> {
    let request = route::parse(line)?;
    if request.transfer.is_some() {
        return None;
    }
    let mut found = Vec::new();
    for i in route::candidates(windows, &request.destination) {
        let target = &windows[i];
        if request.open && route::resolve_app(std::slice::from_ref(target), &request.destination) != Ok(0) {
            return None;
        }
        found.push(target.clone());
    }
    // Z-order is allowed to change. A replaced window, a rename or a
    // duplicate handle is never equivalent to the original set.
    found.sort_unstable_by_key(|t| t.window);
    (found.len() >= 2 && found.windows(2).all(|pair| pair[0].window != pair[1].window)).then_some(found)
}

impl Choice {
    fn offer(scope: Scope, windows: &[Target]) -> Option<Self> {
        Some(Self {
            candidates: candidates(&scope.line, windows)?,
            scope,
            offered: Instant::now(),
            selected: None,
        })
    }

    pub(super) fn for_request(&self, line: &str) -> bool {
        self.scope.line == line
    }

    fn live(&self, current: Option<&Scope>) -> bool {
        current == Some(&self.scope) && self.offered.elapsed() < CHOICE_LIFETIME
    }

    fn select(&mut self, current: Option<&Scope>, selected: Option<&Target>) -> Result<(), Issue> {
        self.selected = None;
        if !self.live(current) {
            return Err(Issue::Stale);
        }
        let target = selected.filter(|t| self.candidates.contains(t)).ok_or(Issue::Missing)?;
        self.selected = Some(target.clone());
        Ok(())
    }

    fn resolve(self, current: Option<&Scope>, selected: Option<&Target>, windows: &[Target]) -> Result<usize, Issue> {
        if !self.live(current) || candidates(&self.scope.line, windows).as_ref() != Some(&self.candidates) {
            return Err(Issue::Stale);
        }
        let target = self.selected.ok_or(Issue::Ambiguous)?;
        if selected != Some(&target) {
            return Err(Issue::Stale);
        }
        windows.iter().position(|t| t == &target).ok_or(Issue::Stale)
    }
}

impl Window {
    fn reset_targets(&mut self) {
        self.desktop.clear_choice();
        self.desktop.targets.clear();
        unsafe {
            SendMessageW(self.child(TARGET), CB_RESETCONTENT, None, None);
        }
    }

    pub(super) fn replace_targets(&mut self, windows: impl IntoIterator<Item = Target>) -> bool {
        self.reset_targets();
        let list = self.child(TARGET);
        for target in windows {
            let s = wide(&label(&target));
            let index = unsafe { SendMessageW(list, CB_ADDSTRING, None, Some(LPARAM(s.as_ptr() as isize))).0 };
            if index != self.desktop.targets.len() as isize {
                self.reset_targets();
                return false;
            }
            self.desktop.targets.push(target);
        }
        true
    }

    pub(super) fn offer_choice(&mut self, line: &str, mode: isize) -> bool {
        self.desktop.choice = Scope::current(self)
            .filter(|s| s.line == line && s.mode == mode)
            .and_then(|s| Choice::offer(s, &self.desktop.targets));
        self.desktop.choice.is_some()
    }

    pub(super) fn chosen_target(&self) -> Option<&Target> {
        let list = self.child(TARGET);
        let index = unsafe { SendMessageW(list, CB_GETCURSEL, None, None).0 };
        let count = unsafe { SendMessageW(list, CB_GETCOUNT, None, None).0 };
        if count != self.desktop.targets.len() as isize {
            return None;
        }
        self.desktop.targets.get(usize::try_from(index).ok()?)
    }

    /// Only the selection-change notification can associate a candidate with
    /// the request. Preselection and a programmatic CB_SETCURSEL cannot.
    pub(super) fn select_candidate(&mut self) -> bool {
        let Some(mut choice) = self.desktop.choice.take() else {
            return false;
        };
        if !choice.for_request(&text(self.child(REQUEST))) {
            return false;
        }
        let result = choice.select(Scope::current(self).as_ref(), self.chosen_target());
        if result == Err(Issue::Stale) {
            set(self.child(HELP), "");
        } else if let Some(request) = route::parse(&choice.scope.line) {
            let indices = route::candidates(&self.desktop.targets, &request.destination);
            self.show_candidates(&request.destination, &indices);
        }
        self.desktop.choice = Some(choice);
        self.status(match result {
            Ok(()) => tr(
                "已选中候选窗口。再次点击任务按钮，继续原指令。",
                "Window selected. Press the task button again to continue the original request.",
            ),
            Err(Issue::Missing) => tr(
                "此窗口与原指令不匹配。请从下方列出的窗口中选择。",
                "This window does not match the request. Choose one of the windows listed below.",
            ),
            Err(_) => tr(
                "选窗已失效。再次点击任务按钮刷新候选，本次不会执行操作。",
                "Selection expired. Press the task button again to refresh the choices. No action will run.",
            ),
        });
        true
    }

    pub(super) fn resolve_choice(&self, choice: Choice, selected: Option<&Target>) -> Result<usize, Issue> {
        choice.resolve(Scope::current(self).as_ref(), selected, &self.desktop.targets)
    }

    // Hidden controls only. No enumeration, UIA, real key states or launches.
    pub(in super::super) fn check_target_picker(&mut self) -> Result<(), ()> {
        let original = text(self.child(REQUEST));
        let help = text(self.child(HELP));
        let scope = Scope {
            line: "打开记事本，然后输入「春游」".into(),
            mode: 0,
            pictures: false,
            auto_actions: false,
            full_authority: false,
            owner: self.h.0 as isize,
            focus: APP_FOCUS_CHANGES.get(),
            edits: ROUTE_EDITS.get(),
        };
        let a = Target {
            window: 11,
            pid: 22,
            created: 33,
            image: "notepad.exe".into(),
            title: "Fixture".into(),
        };
        let b = Target {
            window: 12,
            ..a.clone()
        };
        if !self.replace_targets([a.clone(), b.clone()]) || self.chosen_target().is_some() {
            return Err(());
        }
        let mut choice = Choice::offer(scope.clone(), &self.desktop.targets).ok_or(())?;
        let list = self.child(TARGET);
        unsafe {
            SendMessageW(list, CB_SETCURSEL, Some(WPARAM(1)), None);
        }
        let selected = self.chosen_target().cloned().ok_or(())?;
        choice.select(Some(&scope), Some(&selected)).map_err(|_| ())?;
        self.show_candidates("记事本", &[0, 1]);
        let expected = format!("{}  {}", tr("已选", "Selected"), label(&b));
        if selected != b
            || !text(self.child(HELP)).contains(&expected)
            || !self.replace_targets([b, a])
            || self.chosen_target().is_some()
            || choice.resolve(Some(&scope), Some(&selected), &self.desktop.targets) != Ok(0)
        {
            return Err(());
        }
        self.reset_targets();
        set(self.child(HELP), &help);
        if self.desktop.busy() || text(self.child(REQUEST)) != original {
            return Err(());
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scope() -> Scope {
        Scope {
            line: "打开 Chrome，然后点击搜索按钮".into(),
            mode: 1,
            pictures: false,
            auto_actions: false,
            full_authority: false,
            owner: 1,
            focus: 2,
            edits: 3,
        }
    }

    fn windows() -> [Target; 3] {
        let a = Target {
            window: 11,
            pid: 12,
            created: 13,
            image: "chrome.exe".into(),
            title: "Example".into(),
        };
        let b = Target {
            window: 15,
            ..a.clone()
        };
        let other = Target {
            window: 21,
            image: "other.exe".into(),
            title: "Chrome".into(),
            ..a.clone()
        };
        [a, other, b]
    }

    fn picked() -> Choice {
        let list = windows();
        let mut choice = Choice::offer(scope(), &list).unwrap();
        choice.select(Some(&scope()), Some(&list[2])).unwrap();
        choice
    }

    #[test]
    fn choice_requires_an_explicit_matching_pick_and_follows_identity_across_reordering() {
        let list = windows();
        let fresh = [list[2].clone(), list[0].clone()];
        let try_pick = |choice: Choice, i: usize| choice.resolve(Some(&scope()), Some(&list[i]), &fresh);
        let offered = || Choice::offer(scope(), &list).unwrap();
        assert_eq!(try_pick(offered(), 2), Err(Issue::Ambiguous));
        let mut choice = picked();
        assert_eq!(choice.select(Some(&scope()), Some(&list[1])), Err(Issue::Missing));
        assert_eq!(try_pick(choice, 2), Err(Issue::Ambiguous));
        assert_eq!(try_pick(picked(), 0), Err(Issue::Stale));
        assert_eq!(try_pick(picked(), 2), Ok(0));
        assert_eq!(route::resolve_app(&fresh, "Chrome"), Err(Issue::Ambiguous));
    }

    #[test]
    fn replaced_renamed_missing_or_new_candidates_never_fall_through_to_another_window() {
        let list = windows();
        let check = |fresh: &[Target]| {
            assert_eq!(
                picked().resolve(Some(&scope()), Some(&list[2]), fresh),
                Err(Issue::Stale)
            );
        };
        check(&[]);
        check(&list[..2]);
        check(&list[1..]);
        for index in [0, 2] {
            for field in 0..5 {
                let mut fresh = list.clone();
                let changed = &mut fresh[index];
                match field {
                    0 => changed.window += 100,
                    1 => changed.pid += 1,
                    2 => changed.created += 1,
                    3 => changed.title.push('X'),
                    _ => changed.image = "other.exe".into(),
                }
                check(&fresh);
            }
        }
        let mut extra = list.to_vec();
        extra.push(list[2].clone());
        check(&extra);
        extra[3].window += 100;
        check(&extra);
    }

    #[test]
    fn focus_request_policy_and_elapsed_time_bind_both_selection_and_use() {
        let list = windows();
        for field in 0..8 {
            let mut changed = scope();
            match field {
                0 => changed.line.push('。'),
                1 => changed.mode = 3,
                2 => changed.pictures = true,
                3 => changed.auto_actions = true,
                4 => changed.full_authority = true,
                5 => changed.owner += 1,
                6 => changed.focus += 1,
                _ => changed.edits += 1,
            }
            assert_eq!(picked().select(Some(&changed), Some(&list[2])), Err(Issue::Stale));
            assert_eq!(
                picked().resolve(Some(&changed), Some(&list[2]), &list),
                Err(Issue::Stale)
            );
        }
        assert_eq!(picked().resolve(None, Some(&list[2]), &list), Err(Issue::Stale));
        let mut expired = picked();
        expired.offered = Instant::now() - CHOICE_LIFETIME;
        assert_eq!(expired.select(Some(&scope()), Some(&list[2])), Err(Issue::Stale));
        assert_eq!(
            expired.resolve(Some(&scope()), Some(&list[2]), &list),
            Err(Issue::Stale)
        );
    }

    #[test]
    fn titles_cannot_impersonate_apps_or_disambiguate_a_transfer() {
        let mut list = windows();
        list[0].image = "Example.exe".into();
        let offer = |line: &str| {
            Choice::offer(
                Scope {
                    line: line.into(),
                    ..scope()
                },
                &list,
            )
        };
        assert!(offer("打开 Example，然后点击搜索按钮").is_none());
        assert!(offer("切换到「Example」，然后点击搜索按钮").is_some());
        assert!(offer("从「Chrome」读取包含「春游」的文字，填到「Example」").is_none());
        assert!(offer("open Chrome then type Hello").is_none());
        assert!(offer("open C:\\Example.exe").is_none());
    }
}
