#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
#[path = "../writer_window.rs"]
mod writer_window;

fn main() {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    if let [mode] = &args[..] {
        #[cfg(windows)]
        if mode == "--practice" {
            if writer_window::practice().is_err() {
                std::process::exit(1);
            }
            return;
        }
        #[cfg(windows)]
        if mode == "--check-speech" {
            if writer_window::check_speech().is_err() {
                std::process::exit(1);
            }
            return;
        }
        if mode == "--writing-service" {
            if freefall_windows::service::serve(std::io::stdin().lock(), std::io::stdout().lock()).is_err() {
                std::process::exit(1);
            }
            return;
        }
    }
    if let [flag, directory] = &args[..] {
        if flag == "--self-test" {
            let dir = std::path::Path::new(directory);
            if freefall_windows::document::offline_check(dir).is_err() {
                std::process::exit(1);
            }
            if freefall_windows::service::offline_probe().is_err() {
                std::process::exit(1);
            }
            #[cfg(windows)]
            if writer_window::check_controls(dir).is_err() {
                std::process::exit(1);
            }
            let result = if cfg!(windows) {
                "workflow=ok\nservice=ok\nnative_controls=ok\ncapture=off\nmodel=off\nnotepad=off\n"
            } else {
                "workflow=ok\nservice=ok\nnative_controls=not-run\ncapture=off\nmodel=off\nnotepad=off\n"
            };
            if freefall_windows::document::write_verified(&dir.join("result.txt"), result).is_err() {
                std::process::exit(1);
            }
            return;
        }
    }
    if !args.is_empty() {
        std::process::exit(2);
    }
    #[cfg(windows)]
    if writer_window::run().is_err() {
        writer_window::startup_error();
        std::process::exit(1);
    }
    #[cfg(not(windows))]
    {
        eprintln!("Skydiving for Windows requires Windows. For an offline check use --self-test NEW_DIRECTORY.");
        std::process::exit(2);
    }
}
