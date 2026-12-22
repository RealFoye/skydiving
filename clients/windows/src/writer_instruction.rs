//! Decide the single-window task before touching the window list, launching
//! an application, reading a result or starting a model. Dictation enters here
//! through the same Preview/Start button as a typed request.
use super::*;
use freefall_windows::desktop::guide_request;

#[derive(Debug, PartialEq, Eq)]
pub(super) struct Instruction {
    pub command: usize,
    pub choice: isize,
    pub line: String,
    pub mode: Option<Mode>,
    pub routed: Option<route::Route>,
}

#[derive(Debug, PartialEq, Eq)]
enum Stop {
    Local,
    WindowOnly,
    InvalidOpen,
    Stale,
}

impl Stop {
    fn message(&self) -> &'static str {
        match self {
            Self::Local => tr(
                "本地模式未执行操作，也未调用 AI。要获取指引，请选择窗口和「AI · 只指引」。",
                "No action or AI call in Local mode. For guidance, select a window and choose AI · guide only.",
            ),
            Self::WindowOnly => tr(
                "指引不会打开应用、切换窗口或传值。请选好窗口，再询问操作步骤。本次未发送。",
                "Guidance cannot open apps, switch windows or transfer data. Select a window and ask for steps. Nothing sent.",
            ),
            Self::InvalidOpen => tr(
                "打开应用时请只填写应用名称。不要使用路径或命令行。",
                "To open an app, use its name without a path or command line.",
            ),
            Self::Stale => issue(Issue::Stale),
        }
    }
}

pub(super) fn need_target() -> &'static str {
    tr(
        "请先选择一个已打开的窗口。本次只提供指引，不会打开或切换应用。",
        "Select an open window for guidance. No app will be opened or switched.",
    )
}

pub(super) fn guide_only() -> &'static str {
    tr(
        "本次只指引，不点击、不输入，也不写入文件。",
        "Guidance only for this task. No clicks, typing or file changes.",
    )
}

impl Instruction {
    fn prepare(command: usize, choice: isize, line: String) -> Result<Self, Stop> {
        let mut mode = match (command, choice) {
            (INSPECT | READ_TEXT | TRANSFER, _) | (REVIEW, 0) => None,
            (REVIEW, 1 | 4 | 5) => Some(Mode::Review),
            (REVIEW, 2) => Some(Mode::Guide),
            (REVIEW, 3) => Some(Mode::AutoFill),
            _ => return Err(Stop::Stale),
        };
        let routed = if matches!(command, REVIEW | TRANSFER) && (choice == 2 || guide_request::requested(&line)) {
            if choice == 0 {
                return Err(Stop::Local);
            }
            if command == TRANSFER || guide_request::local_only(&line) {
                return Err(Stop::WindowOnly);
            }
            mode = Some(Mode::Guide);
            None
        } else if command == REVIEW {
            let route = route::parse(&line);
            if route.is_none() && route::requested_open(&line) {
                return Err(Stop::InvalidOpen);
            }
            if let Some(r) = &route {
                if guide_request::requested(&r.task) {
                    if choice == 0 {
                        return Err(Stop::Local);
                    }
                    // The user separately requested an app with the exact
                    // local grammar. Its own checks and approvals still apply.
                    // Only the instructional tail can reach the selected AI.
                    if !r.open || r.transfer.is_some() || !guide_request::teaching_after_open(&r.task) {
                        return Err(Stop::WindowOnly);
                    }
                    mode = Some(Mode::Guide);
                }
            } else if guide_request::unbound_follow_up(&line) {
                return Err(Stop::WindowOnly);
            }
            route
        } else {
            None
        };
        Ok(Self {
            command,
            choice,
            line,
            mode,
            routed,
        })
    }

    pub(super) fn explicit_open(&self) -> bool {
        self.command == REVIEW
            && self.choice != 2
            && self.routed.as_ref().is_some_and(|r| {
                r.open
                    && r.transfer.is_none()
                    && (self.mode != Some(Mode::Guide)
                        || (matches!(self.choice, 1 | 3 | 4 | 5)
                            && !guide_request::requested(&self.line)
                            && guide_request::teaching_after_open(&r.task)))
            })
    }
}

impl Window {
    pub(super) fn dispatch_request(&mut self, command: usize, launched: Option<(Launch, Target)>) {
        let line = text(self.child(REQUEST));
        let choice = unsafe { SendMessageW(self.child(POLICY), CB_GETCURSEL, None, None).0 };
        let plan = Instruction::prepare(command, choice, line.clone());
        match plan {
            Ok(input)
                if launched
                    .as_ref()
                    .is_none_or(|(launch, _)| input.explicit_open() && launch.unchanged(&input.line, choice)) =>
            {
                self.begin_request(input, launched)
            }
            Err(Stop::InvalidOpen)
                if command == REVIEW
                    && choice == 4
                    && launched.is_none()
                    && desktop::clean(&line)
                    && !line.trim().is_empty()
                    && !line.contains("://")
                    && !line.contains('\\')
                    && !guide_request::requested(&line) =>
            {
                self.begin_request(
                    Instruction {
                        command,
                        choice,
                        line,
                        mode: Some(Mode::Review),
                        routed: None,
                    },
                    None,
                )
            }
            other => {
                self.desktop.clear_choice();
                self.status(other.err().unwrap_or(Stop::Stale).message());
            }
        }
    }

    // Only our own hidden controls, with an empty picker and no service.
    // A final speech result runs exactly the same code as Notice::Done.
    pub(in super::super) fn check_guide_request(&mut self) -> Result<(), ()> {
        if self.desktop.busy() || !self.desktop.targets.is_empty() || self.worker.is_some() || self.voice.is_some() {
            return Err(());
        }
        let original = text(self.child(REQUEST));
        let prefs = (self.prefs.auto_actions_v1, self.prefs.full_authority_v1);
        let policy = self.child(POLICY);
        let picture = self.child(PICTURE);
        for (choice, speech, line, expected) in [
            (0, false, "教我打开浏览器", Stop::Local.message()),
            (0, true, "只告诉我怎样打开一个文件", Stop::Local.message()),
            (1, false, "如何在画布上画一棵树？", need_target()),
            (2, false, "画一棵树", need_target()),
            (2, false, "type {result}", Stop::WindowOnly.message()),
            (3, true, "Draw a tree, don't do it for me.", need_target()),
        ] {
            let include = usize::from(choice > 0);
            unsafe {
                SendMessageW(policy, CB_SETCURSEL, Some(WPARAM(choice)), None);
                SendMessageW(picture, BM_SETCHECK, Some(WPARAM(include)), None);
            }
            self.action(POLICY);
            if speech {
                self.complete_dictation(Ok(line.into()));
            } else {
                set(self.child(REQUEST), line);
                self.action(REVIEW);
            }
            if text(self.child(STATUS)) != expected
                || text(self.child(REQUEST)) != line
                || unsafe { SendMessageW(policy, CB_GETCURSEL, None, None).0 } != choice as isize
                || unsafe { SendMessageW(picture, BM_GETCHECK, None, None).0 } != include as isize
                || (self.prefs.auto_actions_v1, self.prefs.full_authority_v1) != prefs
                || self.desktop.busy()
                || !self.desktop.targets.is_empty()
                || self.worker.is_some()
            {
                return Err(());
            }
        }
        unsafe {
            SendMessageW(policy, CB_SETCURSEL, Some(WPARAM(0)), None);
        }
        self.action(POLICY);
        set(self.child(REQUEST), &original);
        Ok(())
    }
}

impl Request {
    // Neither the selected policy nor a model decision may promote a guide
    // into an action. Recheck the final job before observing any window.
    pub(super) fn check_guide_scope(&self, job: &Work) -> Result<(), Issue> {
        let guide = matches!(
            job,
            Work::Session { mode: Mode::Guide, .. }
                | Work::Model { mode: Mode::Guide, .. }
                | Work::FullDesktop { mode: Mode::Guide, .. }
        );
        if guide != (self.mode == Mode::Guide)
            || (guide
                && (self.lane.is_some()
                    || self.steer.is_some()
                    || self.citation.is_some()
                    || self.source.is_some()
                    || self.auto_actions
                    || self.full_authority
                    || self.takeover
                    || self.read_after
                    || self.after.is_some()
                    || self.baseline.is_some()))
        {
            return Err(Issue::ReadOnly);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn review(choice: isize, line: &str) -> Result<Instruction, Stop> {
        Instruction::prepare(REVIEW, choice, line.into())
    }

    #[test]
    fn an_instruction_can_only_narrow_the_selected_policy_for_one_request() {
        let question = "只告诉我怎么在画布上画树，不要操作";
        assert_eq!(review(0, question), Err(Stop::Local));
        for (choice, ordinary) in [
            (1, Mode::Review),
            (2, Mode::Guide),
            (3, Mode::AutoFill),
            (4, Mode::Review),
        ] {
            let guide = review(choice, question).unwrap();
            assert_eq!(guide.mode, Some(Mode::Guide));
            assert!(guide.routed.is_none());
            assert_eq!(guide.choice, choice);
            assert_eq!(guide.line, question);
            assert_eq!(review(choice, "画一棵树").unwrap().mode, Some(ordinary));
        }
        assert_eq!(review(-1, question), Err(Stop::Stale));
        assert_eq!(review(0, "输入「请告诉我如何打开文件」").unwrap().mode, None);
        assert_eq!(review(3, "搜索怎么在画布上画树").unwrap().mode, Some(Mode::AutoFill));
    }

    #[test]
    fn shared_requests_reach_the_expected_dispatch_branches() {
        for row in include_str!("../../../protocol/guide-requests.tsv").lines() {
            let (expected, line) = row.split_once('\t').unwrap();
            for (choice, normal) in [
                (0, None),
                (1, Some(Mode::Review)),
                (3, Some(Mode::AutoFill)),
                (4, Some(Mode::Review)),
            ] {
                let plan = review(choice, line);
                if expected == "pass" {
                    let task = plan.unwrap_or_else(|reason| panic!("{line}: {reason:?}"));
                    assert_eq!(task.mode, normal, "{line}");
                    assert_eq!(task.routed, route::parse(line), "{line}");
                } else if choice == 0 {
                    assert_eq!(plan, Err(Stop::Local), "{line}");
                } else if route::requested_open(&line.to_ascii_lowercase()) {
                    assert_eq!(plan, Err(Stop::WindowOnly));
                } else {
                    let guide = plan.unwrap_or_else(|reason| panic!("{line}: {reason:?}"));
                    assert_eq!(guide.mode, Some(Mode::Guide), "{line}");
                    assert!(guide.routed.is_none());
                    assert!(!guide.explicit_open());
                }
            }
        }
    }

    #[test]
    fn no_guide_route_into_launch_switch_transfer_or_restricted_model_fallback() {
        for line in [
            "打开记事本，然后输入「春游」",
            "切换到「窗口 A」",
            "Open Settings",
            "switch to Office",
            r"打开 C:\apps\private.exe",
            "open shell /x",
            "从「A」读取包含「春游」的文字，填到「B」",
            r#"from "A" read containing "Spring" fill into "B""#,
            "输入「{结果}」",
            "type {result}",
            "本机识字",
        ] {
            assert_eq!(review(2, line), Err(Stop::WindowOnly), "{line}");
        }
        for line in [
            "打开记事本，不要操作",
            "Open the file, do not act",
            "Do not act. Open the file.",
            "不要操作，打开记事本",
            "切换到「窗口 A」，不要执行",
            "从「A」读取包含「春游」的文字，填到「B」，不要操作",
            "请告诉我怎么输入「{结果}」",
        ] {
            assert_eq!(review(0, line), Err(Stop::Local), "{line}");
            for choice in 1..=4 {
                assert_eq!(review(choice, line), Err(Stop::WindowOnly), "{line}");
            }
        }
        assert_eq!(Instruction::prepare(TRANSFER, 2, String::new()), Err(Stop::WindowOnly));
        assert_eq!(Instruction::prepare(TRANSFER, 0, "教我输入".into()), Err(Stop::Local));
        assert_eq!(review(1, "open shell /x"), Err(Stop::InvalidOpen));
        let line = "打开浏览器，然后搜索「只告诉我怎么做，不要操作」";
        let normal = review(1, line).unwrap();
        assert_eq!(normal.routed, route::parse(line));
        assert!(normal.routed.unwrap().open);
        assert_eq!(normal.mode, Some(Mode::Review));
    }

    #[test]
    fn only_an_independently_authorized_open_may_precede_a_teaching_question() {
        for (line, task) in [
            ("打开记事本，然后教我怎么保存", "教我怎么保存"),
            ("open Notepad then show me how to save", "show me how to save"),
            ("Open Notepad then show me how to save", "show me how to save"),
        ] {
            for choice in [1, 3, 4] {
                let plan = review(choice, line).unwrap();
                assert!(plan.explicit_open());
                assert_eq!(plan.mode, Some(Mode::Guide));
                assert_eq!(plan.routed.unwrap().task, task);
            }
            assert_eq!(review(0, line), Err(Stop::Local));
            assert_eq!(review(2, line), Err(Stop::WindowOnly));
        }
        for line in [
            "切换到记事本，然后教我怎么保存",
            "打开记事本，然后不要操作",
            "open Notepad then do not act",
            "打开记事本，教我如何保存，不要操作",
            "打开记事本，然后教我输入「{结果}」",
            "先打开记事本，然后教我怎么保存",
            "Open Notepad then do not act",
            "Please Open Notepad then show me how to save",
        ] {
            assert_eq!(review(1, line), Err(Stop::WindowOnly), "{line}");
        }
        let ordinary = review(1, "打开记事本，然后输入「教我怎么保存」").unwrap();
        assert_eq!(ordinary.mode, Some(Mode::Review));
        assert!(ordinary.explicit_open());
    }

    #[test]
    fn a_guide_cannot_take_action_inherit_authority_or_write_a_cited_document() {
        let now = Instant::now();
        let mut request = Request {
            citation: None,
            steer: None,
            lane: None,
            auto_actions: false,
            full_authority: false,
            takeover: false,
            read_after: false,
            baseline: None,
            source: None,
            after: None,
            mode: Mode::Guide,
            owner: 10,
            t: Target {
                window: 11,
                pid: 22,
                created: 33,
                title: "Fixture".into(),
                image: "fake.exe".into(),
            },
            gate: Arc::new(Gate::default()),
            started_at: now,
            since: now,
            events: mpsc::channel().0,
            reply: mpsc::channel().1,
        };
        let goal = "查询莫高窟哪年入选，整理成Word文档保存到下载文件夹注明来源";
        let session = |mode, pictures| Work::Session {
            setup: Setup {
                provider: Provider::Sample,
                model: String::new(),
                key: String::new(),
            },
            goal: goal.into(),
            mode,
            pictures,
        };
        let guide = session(Mode::Guide, false);
        let blocked = Err(Issue::ReadOnly);
        assert_eq!(request.check_guide_scope(&guide), Ok(()));
        assert_eq!(request.check_guide_scope(&session(Mode::Guide, true)), Ok(()));
        assert_eq!(request.check_guide_scope(&session(Mode::Review, false)), blocked);
        assert_eq!(
            request.check_guide_scope(&Work::Local(vec![Action::Maximize], false)),
            blocked
        );
        assert_eq!(
            request.check_guide_scope(&Work::Transfer(request.t.clone(), "a".into(), "b".into())),
            blocked
        );
        request.auto_actions = true;
        assert_eq!(request.check_guide_scope(&guide), blocked);
        request.auto_actions = false;
        request.full_authority = true;
        assert_eq!(request.check_guide_scope(&guide), blocked);
        request.full_authority = false;
        request.takeover = true;
        assert_eq!(request.check_guide_scope(&guide), blocked);
        request.takeover = false;
        request.citation = Some(CitedDocument::parse(goal).unwrap());
        assert_eq!(request.check_guide_scope(&guide), blocked);
        request.citation = None;
        request.mode = Mode::AutoFill;
        assert_eq!(request.check_guide_scope(&guide), blocked);
    }
}
