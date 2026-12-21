//! Opt-in WinHTTP fixture. Only the matching test server on a reserved
//! loopback port. No GUI, capture, hotkeys, OS input or user configuration.
#![cfg(windows)]
use freefall_windows::{
    agent::{Mode, Next, Planner, Task},
    desktop::{Action, Control, Gate, Issue, Kind},
    service::{Provider, Setup},
};

#[test]
#[ignore = "Use check_planner_http.py with a disposable local model"]
fn planner_over_local_winhttp() {
    let provider = match std::env::var("SKYDIVING_FIXTURE_PORT").as_deref() {
        Ok("11434") => Provider::Ollama,
        Ok("1234") => Provider::LmStudio,
        _ => panic!("start the fixture"),
    };
    let setup = || Setup {
        provider,
        model: "fixture-model".into(),
        key: String::new(),
    };
    let mut client = Planner::new(setup(), false).unwrap();
    let mut task = Task::new("填入测试并搜索", Mode::Review).unwrap();
    let mut controls = vec![
        Control {
            kind: Kind::Field,
            name: "关键词".into(),
            id: "never-export".into(),
            bounds: [1, 2, 3, 4],
        },
        Control {
            kind: Kind::Button,
            name: "搜索".into(),
            id: "never-export".into(),
            bounds: [7, 9, 40, 40],
        },
    ];
    let gate = Gate::default();
    for expected in [
        Action::Fill {
            field: "关键词".into(),
            value: "周五".into(),
        },
        Action::Click("搜索".into()),
    ] {
        assert_eq!(
            client.decide(&task, &controls, None, &gate).unwrap(),
            Next::Act(expected.clone())
        );
        task.receipt(expected);
        controls.reverse();
    }
    assert_eq!(client.decide(&task, &controls, None, &gate), Err(Issue::Repeated));
    let mut vision = Planner::new(setup(), true).unwrap();
    let task = Task::new("搜索在哪里", Mode::Guide).unwrap();
    let fixture = std::fs::read(std::env::var("SKYDIVING_FIXTURE_IMAGE").unwrap()).unwrap();
    assert_eq!(
        vision.decide(&task, &controls, Some(&fixture), &gate).unwrap(),
        Next::Guide(1, "右边".into())
    );
    assert_eq!(
        vision.decide(&task, &controls, Some(&fixture), &gate),
        Err(Issue::InvalidPlan)
    );
    gate.cancel();
    assert_eq!(
        vision.decide(&task, &controls, Some(&fixture), &gate),
        Err(Issue::Stale)
    );
}

#[test]
#[ignore = "Use check_portable.py with a local stub and a packaged planner beside the test EXE"]
fn portable_planner_uses_shared_scheduler() {
    let provider = match std::env::var("SKYDIVING_FIXTURE_PORT").as_deref() {
        Ok("11434") => Provider::Ollama,
        Ok("1234") => Provider::LmStudio,
        _ => panic!("start the fixture"),
    };
    let setup = Setup {
        provider,
        model: "fixture-model".into(),
        key: String::new(),
    };
    assert!(freefall_windows::portable::available());
    let mut planner = Planner::bundled(setup, false).unwrap();
    let gate = Gate::default();
    planner.prepare(&gate).unwrap();
    let mut task = Task::new("先写主题，同时写提醒，再把两者合并，然后填入标题", Mode::Review).unwrap();
    let controls = [Control {
        kind: Kind::Field,
        name: "标题".into(),
        id: "not-shared".into(),
        bounds: [2, 3, 4, 5],
    }];
    let expected = Action::Fill {
        field: "标题".into(),
        value: "春游请带水".into(),
    };
    assert_eq!(
        planner.decide(&task, &controls, None, &gate),
        Ok(Next::Act(expected.clone()))
    );
    task.receipt(expected);
    assert_eq!(
        planner.decide(&task, &controls, None, &gate),
        Ok(Next::Reply("已核对".into()))
    );
    gate.cancel();
    assert_eq!(planner.decide(&task, &controls, None, &gate), Err(Issue::Stale));
}

#[test]
#[ignore = "Use check_session.py with the private bundle and synthetic v1 events"]
fn portable_private_v1_session() {
    use freefall_client_core::{
        protocol::{AxElement, Mode as InputMode},
        session::window::{LaneTag, Update, WindowClient},
    };
    use freefall_windows::portable::SessionWorker;
    use std::time::{Duration, Instant};
    let setup = Setup {
        provider: match std::env::var("SKYDIVING_FIXTURE_PORT").as_deref() {
            Ok("11434") => Provider::Ollama,
            Ok("1234") => Provider::LmStudio,
            _ => panic!("start the fixture"),
        },
        model: "fixture-model".into(),
        key: String::new(),
    };
    let jpeg = std::fs::read(std::env::var("SKYDIVING_FIXTURE_IMAGE").unwrap()).unwrap();
    for (goal, expected, pictures, mode) in [
        ("输入测试文字", "type #1 \"纸飞机\"", false, InputMode::Background),
        ("指出搜索框", "point #1", true, InputMode::Guide),
        ("点击删除", "press #2", false, InputMode::Background),
    ] {
        let pipe = SessionWorker::start(&setup, pictures).unwrap();
        let mut client = WindowClient::begin(pipe, "Fixture.exe", mode, pictures).unwrap();
        let started = Instant::now();
        let mut seen = Vec::new();
        let mut reviewed = false;
        loop {
            assert!(started.elapsed() < Duration::from_secs(25), "no response to {goal}");
            let Some(event) = client.poll(Duration::from_millis(50)).unwrap() else {
                continue;
            };
            match event {
                Update::Ready => {
                    let controls = vec![
                        AxElement {
                            n: Some(1),
                            role: "field".into(),
                            title: Some("搜索".into()),
                            x: 2,
                            y: 5,
                            w: 48,
                            h: 10,
                            ..Default::default()
                        },
                        AxElement {
                            n: Some(2),
                            role: "button".into(),
                            title: Some("Delete".into()),
                            x: 70,
                            y: 20,
                            w: 25,
                            h: 10,
                            ..Default::default()
                        },
                    ];
                    assert_eq!(
                        client.observe([128, 96], controls, pictures.then_some(&jpeg)).unwrap(),
                        1
                    );
                    client.task(goal).unwrap();
                }
                Update::Review(r) => {
                    assert_eq!(r.operation.as_deref(), Some("press #2"));
                    assert_eq!(r.element_table.as_deref(), Some("w1"));
                    assert_eq!(expected, "press #2");
                    assert!(!reviewed);
                    reviewed = true;
                    client.confirm(&r.confirm_id, true).unwrap();
                }
                Update::Execute { command, approved, .. } => {
                    assert_eq!(command.frame_seq, Some(1));
                    assert_eq!(command.mode, Some(mode));
                    if command.line.starts_with(expected) {
                        assert_eq!(approved, expected == "press #2");
                        assert_eq!(command.element.as_ref().unwrap().table, "w1");
                    } else {
                        assert!(
                            command.line.starts_with("done"),
                            "unexpected command {:?}",
                            command.line
                        );
                    }
                    client.finish(&command.cmd_id, true).unwrap();
                    seen.push(command.line);
                }
                Update::Done => break,
                Update::Say(_) | Update::Progress => {}
                Update::Question(_) => panic!("questions not negotiated"),
            }
        }
        assert_eq!(seen.len(), 2, "{goal}: {seen:?}");
        assert!(seen[0].starts_with(expected));
        assert_eq!(reviewed, expected == "press #2");
    }

    // Exercise independent private processes concurrently. The local model
    // fixture waits until all three streams overlap. Hold task A's approval,
    // pause B and let C finish before resuming either one.
    const GROUP: &str = "0f279156-925a-4c50-9ae3-7f0b7486bc45";
    let controls = || {
        vec![
            AxElement {
                n: Some(1),
                role: "field".into(),
                title: Some("搜索".into()),
                x: 2,
                y: 5,
                w: 48,
                h: 10,
                ..Default::default()
            },
            AxElement {
                n: Some(2),
                role: "button".into(),
                title: Some("Delete".into()),
                x: 70,
                y: 20,
                w: 25,
                h: 10,
                ..Default::default()
            },
        ]
    };
    // Optional local private-worker fixture. The first synthetic provider
    // response is deliberately held while we replace the task on this pipe.
    if std::env::var("SKYDIVING_FIXTURE_STEER").as_deref() == Ok("1") {
        let pipe = SessionWorker::start(&setup, false).unwrap();
        let mut client = WindowClient::begin_steering(pipe, "Fixture.exe").unwrap();
        assert_eq!(client.poll(Duration::from_secs(12)).unwrap(), Some(Update::Ready));
        assert_eq!(client.observe([128, 96], controls(), None).unwrap(), 1);
        client.task("SteerOriginal 在搜索框中输入橙色").unwrap();
        let started = Instant::now();
        while !client.can_steer() {
            assert!(
                started.elapsed() < Duration::from_secs(10),
                "missing user origin or steering negotiation"
            );
            assert!(matches!(
                client.poll(Duration::from_millis(20)).unwrap(),
                None | Some(Update::Progress)
            ));
        }
        let delay = Instant::now();
        while delay.elapsed() < Duration::from_millis(400) {
            assert!(matches!(
                client.poll(Duration::from_millis(20)).unwrap(),
                None | Some(Update::Progress)
            ));
        }
        client.request_steering("a11d22cc-6222-4333-8444-c1d000002220").unwrap();
        while !client.steering_ready() {
            assert!(started.elapsed() < Duration::from_secs(14), "missing bound stop");
            assert!(matches!(
                client.poll(Duration::from_millis(20)).unwrap(),
                None | Some(Update::Progress)
            ));
        }
        assert_eq!(client.observe([128, 96], controls(), None).unwrap(), 2);
        client.revise("SteerChange 改用蓝色").unwrap();
        let mut resumed = false;
        let mut reviewed = None;
        let mut outputs = Vec::new();
        loop {
            assert!(
                started.elapsed() < Duration::from_secs(28),
                "missing revised completion"
            );
            match client.poll(Duration::from_millis(20)).unwrap() {
                None => {}
                Some(Update::Progress) => resumed |= client.can_steer(),
                Some(Update::Say(_)) => assert!(resumed),
                Some(Update::Review(r)) => {
                    assert!(resumed && outputs.is_empty() && reviewed.is_none());
                    assert_eq!(r.operation.as_deref(), Some("type #1 \"蓝色\""));
                    assert_eq!(r.element_table.as_deref(), Some("w2"));
                    reviewed = Some(r.cmd_id.unwrap());
                    client.confirm(&r.confirm_id, true).unwrap();
                }
                Some(Update::Execute { command, approved, .. }) => {
                    assert!(resumed);
                    assert!(command.target.is_none());
                    assert_eq!(command.frame_seq, Some(2));
                    assert_eq!(command.mode, Some(InputMode::Background));
                    if outputs.is_empty() {
                        assert!(approved);
                        assert_eq!(reviewed.as_ref(), Some(&command.cmd_id));
                        assert_eq!(command.line, "type #1 \"蓝色\"");
                        assert_eq!(command.element.as_ref().unwrap().table, "w2");
                    } else {
                        assert!(!approved);
                        assert!(command.line.starts_with("done"));
                    }
                    client.finish(&command.cmd_id, true).unwrap();
                    outputs.push(command.line);
                }
                Some(Update::Done) => break,
                other => panic!("unbound update during amendment: {other:?}"),
            }
        }
        assert!(resumed);
        assert_eq!(outputs.len(), 2);
    }

    let mut lanes = Vec::new();
    for n in 1..=3 {
        let pipe = SessionWorker::start(&setup, false).unwrap();
        let tag = LaneTag::new(n, &format!("Fixture{n}.exe"), GROUP, &format!("{n}-827-333")).unwrap();
        let mut client = WindowClient::begin_lane(pipe, tag).unwrap();
        assert_eq!(client.poll(Duration::from_secs(12)).unwrap(), Some(Update::Ready));
        client.observe([128, 96], controls(), None).unwrap();
        let goal = ["LaneAlpha 点击删除", "LaneBeta 输入青竹", "LaneGamma 输入银杏"][n as usize - 1];
        client.task(goal).unwrap();
        if n == 2 {
            client.pause(true).unwrap();
        }
        lanes.push(client);
    }
    let started = Instant::now();
    let mut done = [false; 3];
    let mut commands = [0; 3];
    let mut review: Option<String> = None;
    let mut released = false;
    while !done.iter().all(|v| *v) {
        assert!(
            started.elapsed() < Duration::from_secs(30),
            "no lane response: {done:?}"
        );
        if done[2] && review.is_some() && !released {
            assert_eq!(commands, [0, 0, 2]);
            let id = review.take().unwrap();
            lanes[0].confirm(&id, true).unwrap();
            lanes[1].observe([128, 96], controls(), None).unwrap();
            lanes[1].pause(false).unwrap();
            released = true;
        }
        for i in 0..3 {
            if done[i] || (i == 0 && review.is_some()) || (i == 1 && !released) {
                continue;
            }
            let c = &mut lanes[i];
            let Some(ev) = c.poll(Duration::from_millis(25)).unwrap() else {
                continue;
            };
            match ev {
                Update::Ready => panic!("duplicate connection"),
                Update::Question(_) => panic!("questions not negotiated"),
                Update::Progress | Update::Say(_) => {}
                Update::Review(r) => {
                    assert_eq!(i, 0);
                    assert_eq!(r.element_table.as_deref(), Some("l1w1"));
                    assert_eq!(r.operation.as_deref(), Some("press #2"));
                    assert!(!released);
                    review = Some(r.confirm_id);
                }
                Update::Execute { command, approved, .. } => {
                    assert_eq!(command.mode, Some(InputMode::Background));
                    assert!(command.target.is_none());
                    if commands[i] == 0 {
                        assert_eq!(command.line, ["press #2", "type #1 \"青竹\"", "type #1 \"银杏\""][i]);
                        assert_eq!(command.element.as_ref().unwrap().table, format!("l{}w1", i + 1));
                        assert_eq!(approved, i == 0);
                    } else {
                        assert!(command.line.starts_with("done"));
                        assert!(!approved);
                    }
                    commands[i] += 1;
                    c.finish(&command.cmd_id, true).unwrap();
                }
                Update::Done => {
                    assert_eq!(commands[i], 2);
                    done[i] = true;
                }
            }
        }
    }
    assert!(released);
}

/// Real private v1 pipes, synthetic controls and a simulated paint receipt.
/// No window, image, GUI automation, physical input or user configuration.
#[test]
#[ignore = "Use check_local_tasks.py with a packaged worker, fake controls and synthetic frames"]
fn portable_user_workflows() {
    use freefall_client_core::{
        protocol::AxElement,
        session::window::{Update, WindowClient},
    };
    use freefall_windows::portable::SessionWorker;
    use std::time::{Duration, Instant};
    let setup = Setup {
        provider: match std::env::var("SKYDIVING_FIXTURE_PORT").as_deref() {
            Ok("11434") => Provider::Ollama,
            Ok("1234") => Provider::LmStudio,
            _ => panic!("use the local test server"),
        },
        model: "fixture-model".into(),
        key: String::new(),
    };
    let root = std::path::PathBuf::from(std::env::var("SKYDIVING_FIXTURE_FRAMES").unwrap());
    let frame = |n: usize| std::fs::read(root.join(format!("{n}.jpg"))).unwrap();
    let field = |title: &str| {
        vec![AxElement {
            n: Some(1),
            role: "field".into(),
            title: Some(title.into()),
            x: 2,
            y: 5,
            w: 48,
            h: 10,
            ..Default::default()
        }]
    };
    for case in 0..3 {
        let pipe = SessionWorker::start(&setup, case == 2).unwrap();
        let mut c = match case {
            0 => WindowClient::begin_interactive(pipe, "Fixture.exe", false, false),
            1 => WindowClient::begin_interactive(pipe, "msedge.exe", false, false),
            _ => WindowClient::begin_painting(pipe, "mspaint.exe"),
        }
        .unwrap();
        let (mut answered, mut reviewed, mut operated) = (false, 0, 0);
        let start = Instant::now();
        loop {
            assert!(start.elapsed() < Duration::from_secs(24), "workflow {case} timed out");
            let Some(event) = c.poll(Duration::from_millis(100)).unwrap() else {
                continue;
            };
            match event {
                Update::Ready => {
                    if case == 2 {
                        c.observe([240, 170], vec![], Some(&frame(0))).unwrap();
                        c.task("在当前画布上画一棵树").unwrap();
                    } else {
                        c.observe([240, 170], field("输入框"), None).unwrap();
                        if case == 0 {
                            c.task("在空白框填入关键词").unwrap();
                        } else {
                            c.lookup("查一下新馆哪一年开放", &"a73b".repeat(8)).unwrap();
                        }
                    }
                }
                Update::Question(q) => {
                    assert!(case == 0 && !answered && q.prompt == "要输入哪一个词？");
                    assert!(c.observe([240, 170], field("过期"), None).is_err());
                    c.answer(&q, "蓝风筝").unwrap();
                    assert!(c.answer(&q, "重复").is_err());
                    c.observe([240, 170], field("更新的输入框"), None).unwrap();
                    answered = true;
                }
                Update::Review(r) => {
                    assert_eq!(case, 2);
                    assert_eq!(reviewed, operated);
                    let line = r.operation.as_deref().unwrap();
                    assert!(line.starts_with("drag ") && c.operation(line).is_ok());
                    c.confirm(&r.confirm_id, true).unwrap();
                    reviewed += 1;
                }
                Update::Execute { command, approved, .. } => {
                    let done = command.line.starts_with("done");
                    if !done {
                        if case == 0 {
                            assert!(answered && !approved && operated == 0);
                            assert_eq!(command.frame_seq, Some(2));
                            assert_eq!(command.line, "type #1 \"蓝风筝\"");
                        } else {
                            assert!(case == 2 && approved && reviewed == operated + 1);
                            assert_eq!(command.frame_seq, Some(reviewed as u32));
                            assert!(command.line.starts_with("drag "));
                        }
                        operated += 1;
                    }
                    c.finish(&command.cmd_id, true).unwrap();
                    if !done && case == 2 {
                        c.observe([240, 170], vec![], Some(&frame(operated))).unwrap();
                    }
                }
                Update::Done => break,
                Update::Progress | Update::Say(_) => {}
            }
        }
        assert_eq!(operated, [1, 0, 2][case]);
        assert_eq!(reviewed, if case == 2 { 2 } else { 0 });
        assert_eq!(
            c.source_excerpt(),
            (case == 1).then_some("2009 | Year of opening: 2009")
        );
    }
}

#[test]
#[ignore = "Use check_session.py with SKYDIVING_FIXTURE_GUIDE=1 and the private bundle"]
fn portable_guide_shapes() {
    use freefall_client_core::{
        lines::Line,
        protocol::{AxElement, Mode as InputMode},
        session::window::{Guide, Update, WindowClient},
    };
    use freefall_windows::portable::SessionWorker;
    use std::time::{Duration, Instant};
    assert_eq!(std::env::var("SKYDIVING_FIXTURE_GUIDE").as_deref(), Ok("1"));
    let setup = Setup {
        provider: match std::env::var("SKYDIVING_FIXTURE_PORT").as_deref() {
            Ok("11434") => Provider::Ollama,
            Ok("1234") => Provider::LmStudio,
            _ => panic!("start the fixture"),
        },
        model: "fixture-model".into(),
        key: String::new(),
    };
    let pipe = SessionWorker::start(&setup, false).unwrap();
    let mut client = WindowClient::begin_guide(pipe, "Fixture.exe", false).unwrap();
    let controls = vec![
        AxElement {
            n: Some(1),
            role: "field".into(),
            title: Some("搜索".into()),
            x: 2,
            y: 5,
            w: 48,
            h: 10,
            ..Default::default()
        },
        AxElement {
            n: Some(2),
            role: "button".into(),
            title: Some("Delete".into()),
            x: 70,
            y: 20,
            w: 25,
            h: 10,
            ..Default::default()
        },
    ];
    assert_eq!(client.poll(Duration::from_secs(12)).unwrap(), Some(Update::Ready));
    assert_eq!(client.observe([128, 96], controls, None).unwrap(), 1);
    client.task("GuideShapes 请给搜索框画方框").unwrap();
    let started = Instant::now();
    let mut count = 0;
    loop {
        assert!(started.elapsed() < Duration::from_secs(25), "no Guide response");
        let Some(event) = client.poll(Duration::from_millis(50)).unwrap() else {
            continue;
        };
        match event {
            Update::Ready | Update::Review(_) => panic!("unexpected connection or input review"),
            Update::Question(_) => panic!("questions not negotiated"),
            Update::Progress | Update::Say(_) => {}
            Update::Execute {
                command,
                line,
                approved,
            } => {
                assert_eq!(command.mode, Some(InputMode::Guide));
                assert_eq!(command.seq, Some(1));
                assert_eq!(command.frame_seq, Some(1));
                assert!(!approved && !line.posts_input());
                let Line::NoInput { verb } = line else {
                    panic!("Guide must not execute input")
                };
                if count == 0 {
                    assert_eq!(verb, "draw");
                    assert_eq!(command.line, "box #1");
                    assert_eq!(Guide::parse(&command.line), Some(Guide::Box(1)));
                    let el = command.element.unwrap();
                    assert_eq!((el.table.as_str(), el.n), ("w1", 1));
                    let center = command.target.unwrap();
                    assert_eq!((center.x, center.y, center.display), (26., 10., Some(0)));
                } else {
                    assert_eq!(count, 1, "unexpected extra command");
                    assert_eq!(verb, "done");
                    assert!(command.element.is_none() && command.target.is_none());
                }
                client.finish(&command.cmd_id, true).unwrap();
                count += 1;
            }
            Update::Done => break,
        }
    }
    assert_eq!(count, 2);
}
