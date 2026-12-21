//! Display-only task timing. No window titles, full image paths or task text.
use super::*;

fn known_app(image: &str) -> Option<&'static str> {
    Some(match image.to_ascii_lowercase().as_str() {
        "chrome.exe" => "Chrome",
        "msedge.exe" => "Edge",
        "firefox.exe" => "Firefox",
        "winword.exe" => "Word",
        "notepad.exe" => tr("记事本", "Notepad"),
        "mspaint.exe" => tr("画图", "Paint"),
        "photoshop.exe" => "Photoshop",
        "krita.exe" => "Krita",
        "paintdotnet.exe" => "Paint.NET",
        "inkscape.exe" => "Inkscape",
        "whiteboard.exe" => tr("白板", "Whiteboard"),
        "explorer.exe" => tr("文件资源管理器", "File Explorer"),
        "calc.exe" | "calculatorapp.exe" => tr("计算器", "Calculator"),
        _ => return None,
    })
}

fn stamp(elapsed: Duration, image: &str) -> String {
    let time = format!("+{:.1} {}", elapsed.as_secs_f64(), tr("秒", "s"));
    match known_app(image) {
        Some(app) => format!("{time} · {app}"),
        None => time,
    }
}

impl Request {
    pub(super) fn stamp(&self) -> String {
        stamp(self.started_at.elapsed(), &self.t.image)
    }

    pub(super) fn answered_after(&self, elapsed: Duration) -> Result<(), Issue> {
        let message = format!(
            "{} · {} {:.1} {}",
            self.stamp(),
            tr("等待回答", "Reply wait"),
            elapsed.as_secs_f64(),
            tr("秒", "s")
        );
        self.events.send(Event::Report(message)).map_err(|_| Issue::Stale)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timeline_uses_a_fixed_label_and_never_echoes_a_path() {
        let d = Duration::from_millis(1260);
        let label = stamp(d, "WINWORD.EXE");
        assert!(label.starts_with("+1.3 ") && label.ends_with(" · Word"));
        for name in ["customer file.exe", r"C:\private\WINWORD.EXE", "chrome.exe\nsecret"] {
            assert_eq!(stamp(d, name), stamp(d, ""));
        }
        assert!(stamp(Duration::from_secs(899), "Photoshop.exe").starts_with("+899.0 "));
    }
}
