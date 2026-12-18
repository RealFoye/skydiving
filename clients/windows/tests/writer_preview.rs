//! Invoke the real entrypoint without screen, model, Notepad or OS input.
use std::fs;
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

#[test]
fn standalone_receipt_requires_a_new_directory_and_reports_what_ran() {
    let dir = std::env::temp_dir().join(format!(
        "Skydiving 预览-{}-{}",
        std::process::id(),
        SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
    ));
    let run = || {
        Command::new(env!("CARGO_BIN_EXE_skydiving"))
            .arg("--self-test")
            .arg(&dir)
            .status()
            .unwrap()
    };
    assert!(run().success());
    let receipt = fs::read_to_string(dir.join("result.txt")).unwrap();
    assert!(receipt.contains("workflow=ok\nservice=ok\n"));
    assert!(receipt.contains("capture=off\nmodel=off\nnotepad=off\n"));
    assert!(receipt.contains(if cfg!(windows) {
        "native_controls=ok\n"
    } else {
        "native_controls=not-run\n"
    }));
    if cfg!(windows) {
        assert_eq!(fs::read_to_string(dir.join("窗口核对.txt")).unwrap(), "测试\r\n草稿");
    }
    assert_eq!(
        fs::read_to_string(dir.join("核对记录.txt")).unwrap(),
        "第一行 · Skydiving\r\n第二行 🌱\r\nclick 20 30"
    );
    assert!(!run().success());
    assert_eq!(fs::read_to_string(dir.join("result.txt")).unwrap(), receipt);
    fs::remove_dir_all(dir).unwrap();
}
