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
