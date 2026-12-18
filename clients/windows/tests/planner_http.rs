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
