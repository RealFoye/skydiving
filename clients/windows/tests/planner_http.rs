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
