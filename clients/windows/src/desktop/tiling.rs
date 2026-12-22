//! OS-neutral helpers for full-desktop mode: window tiling geometry,
//! safe `open "Name"` classification, and overlay draw command parsing.

use freefall_client_core::lines::TilePosition;

#[cfg(any(windows, test))]
use crate::desktop::{self, launch::safe_image};

/// Known user folders allowed in `open "Name"` without arbitrary path access.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KnownFolder {
    Desktop,
    Downloads,
    Documents,
    Pictures,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpenKind {
    Folder(KnownFolder),
    App(String),
}

/// Compute target window bounds `[left, top, right, bottom]` inside a monitor
/// work area `[left, top, right, bottom]`. Works with negative coordinates on
/// secondary monitors.
pub fn tile_rect(work: [i32; 4], pos: TilePosition) -> [i32; 4] {
    let [l, t, r, b] = work;
    let w = (r - l).max(1);
    let h = (b - t).max(1);
    match pos {
        TilePosition::Left => [l, t, l + w / 2, b],
        TilePosition::Right => [l + w / 2, t, r, b],
        TilePosition::Top => [l, t, r, t + h / 2],
        TilePosition::Bottom => [l, t + h / 2, r, b],
        TilePosition::Max => [l, t, r, b],
        TilePosition::Center => {
            let cw = (i64::from(w) * 80 / 100).max(1) as i32;
            let ch = (i64::from(h) * 82 / 100).max(1) as i32;
            let x = l + (w - cw) / 2;
            let y = t + (h - ch) / 2;
            [x, y, x + cw, y + ch]
        }
    }
}

/// Classify a brain `open "Name"` request as either a standard user folder or
/// an app name. Rejects paths, URLs, control chars and script/shell hosts.
#[cfg(any(windows, test))]
pub fn classify_open(raw: &str) -> Result<OpenKind, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.chars().count() > 200
        || !desktop::clean(trimmed)
        || trimmed.contains(['\\', '/'])
        || trimmed.contains("://")
        || trimmed.contains("..")
    {
        return Err("bad_command: invalid open target".into());
    }
    let lower = trimmed.to_ascii_lowercase();
    let folder = match lower.as_str() {
        "桌面" | "desktop" => Some(KnownFolder::Desktop),
        "下载" | "下载文件夹" | "downloads" | "download" => Some(KnownFolder::Downloads),
        "文档" | "我的文档" | "documents" => Some(KnownFolder::Documents),
        "图片" | "pictures" | "photos" => Some(KnownFolder::Pictures),
        _ => None,
    };
    if let Some(f) = folder {
        return Ok(OpenKind::Folder(f));
    }
    let exe = if lower.ends_with(".exe") {
        lower.clone()
    } else {
        format!("{lower}.exe")
    };
    if let Some(images) = crate::desktop::route::known_images(trimmed) {
        if images.iter().any(|img| !safe_image(img)) {
            return Err("bad_command: refused shell or unsafe open target".into());
        }
    } else if !safe_image(&exe) {
        return Err("bad_command: refused shell or unsafe open target".into());
    }
    Ok(OpenKind::App(trimmed.to_owned()))
}

/// Match a window's executable basename or title against a requested app name.
pub fn window_matches(image: &str, title: &str, query: &str) -> bool {
    let q = query.trim();
    if q.is_empty() {
        return false;
    }
    if let Some(images) = crate::desktop::route::known_images(q) {
        return images.iter().any(|img| image.eq_ignore_ascii_case(img));
    }
    let lower_img = image.to_ascii_lowercase();
    if lower_img.eq_ignore_ascii_case(q)
        || lower_img
            .strip_suffix(".exe")
            .is_some_and(|stem| stem.eq_ignore_ascii_case(q))
    {
        return true;
    }
    let lower_q = q.to_ascii_lowercase();
    title.to_ascii_lowercase().contains(&lower_q)
}

/// Result of parsing a brain `draw` or `point` overlay line in desktop pixels.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OverlayAction {
    Clear,
    Mark { rect: [i32; 4], label: String },
    Answer(String),
}

fn map_point(px: f64, py: f64, region: [f64; 4], frame: [u32; 2]) -> Option<(i32, i32)> {
    let [fw, fh] = frame;
    if fw == 0 || fh == 0 || !px.is_finite() || !py.is_finite() {
        return None;
    }
    let sx = region[2] / f64::from(fw);
    let sy = region[3] / f64::from(fh);
    let x = region[0] + px * sx;
    let y = region[1] + py * sy;
    if x.abs() > 100_000.0 || y.abs() > 100_000.0 {
        return None;
    }
    Some((x.round() as i32, y.round() as i32))
}

fn first_quoted(s: &str) -> Option<String> {
    let start = s.find('"')?;
    let rest = &s[start + 1..];
    let mut out = String::new();
    let mut escaped = false;
    for ch in rest.chars() {
        if escaped {
            match ch {
                'n' => out.push('\n'),
                't' => out.push('\t'),
                other => out.push(other),
            }
            escaped = false;
        } else if ch == '\\' {
            escaped = true;
        } else if ch == '"' {
            return Some(out);
        } else {
            out.push(ch);
        }
    }
    None
}

fn parse_nums(s: &str, count: usize) -> Option<Vec<f64>> {
    let mut nums = Vec::with_capacity(count);
    for tok in s.split(|c: char| c.is_whitespace() || c == ',') {
        if tok.is_empty() {
            continue;
        }
        if let Ok(v) = tok.parse::<f64>()
            && v.is_finite()
        {
            nums.push(v);
            if nums.len() == count {
                return Some(nums);
            }
        } else {
            break;
        }
    }
    None
}

/// Convert a `draw` / `point` wire line into an overlay action in physical
/// desktop coordinates. Returns `None` for non-visual or unparseable forms.
pub fn parse_overlay_command(raw: &str, region: [f64; 4], frame: [u32; 2]) -> Option<OverlayAction> {
    let trimmed = raw.trim();
    let (verb, rest) = trimmed
        .split_once(char::is_whitespace)
        .map_or((trimmed, ""), |(v, r)| (v, r.trim()));
    let verb = verb.to_ascii_lowercase();
    if verb == "clear" {
        return Some(OverlayAction::Clear);
    }
    if verb == "answer" {
        let text = first_quoted(rest)?;
        return (!text.trim().is_empty()).then_some(OverlayAction::Answer(text));
    }
    let label = first_quoted(rest).unwrap_or_default();
    let rect = match verb.as_str() {
        "box" | "highlight" | "ellipse" => {
            let n = parse_nums(rest, 4)?;
            let (x1, y1) = map_point(n[0], n[1], region, frame)?;
            let (x2, y2) = map_point(n[0] + n[2].max(16.0), n[1] + n[3].max(16.0), region, frame)?;
            [x1, y1, x2, y2]
        }
        "circle" => {
            let n = parse_nums(rest, 3)?;
            let r = n[2].max(12.0);
            let (x1, y1) = map_point(n[0] - r, n[1] - r, region, frame)?;
            let (x2, y2) = map_point(n[0] + r, n[1] + r, region, frame)?;
            [x1, y1, x2, y2]
        }
        "arrow" | "line" => {
            let n = parse_nums(rest, 4)?;
            let (x1, y1) = map_point(n[0], n[1], region, frame)?;
            let (x2, y2) = map_point(n[2], n[3], region, frame)?;
            let pad = 10;
            [x1.min(x2) - pad, y1.min(y2) - pad, x1.max(x2) + pad, y1.max(y2) + pad]
        }
        "step" => {
            let n = parse_nums(rest, 3)?;
            let (x, y) = map_point(n[1], n[2], region, frame)?;
            let r = 24;
            [x - r, y - r, x + r, y + r]
        }
        "label" | "card" | "text" | "point" => {
            let n = parse_nums(rest, 2)?;
            let (x, y) = map_point(n[0], n[1], region, frame)?;
            [x - 20, y - 20, x + 20, y + 20]
        }
        _ => return None,
    };
    Some(OverlayAction::Mark { rect, label })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tiles_all_six_positions_including_negative_monitor_origin() {
        let work = [-1920, 40, 0, 1080];
        assert_eq!(tile_rect(work, TilePosition::Left), [-1920, 40, -960, 1080]);
        assert_eq!(tile_rect(work, TilePosition::Right), [-960, 40, 0, 1080]);
        assert_eq!(tile_rect(work, TilePosition::Top), [-1920, 40, 0, 560]);
        assert_eq!(tile_rect(work, TilePosition::Bottom), [-1920, 560, 0, 1080]);
        assert_eq!(tile_rect(work, TilePosition::Max), work);
        let center = tile_rect(work, TilePosition::Center);
        assert!(center[0] > work[0] && center[2] < work[2]);
        assert!(center[1] > work[1] && center[3] < work[3]);
    }

    #[test]
    fn classifies_safe_apps_and_folders_and_blocks_shells() {
        assert_eq!(classify_open("Downloads"), Ok(OpenKind::Folder(KnownFolder::Downloads)));
        assert_eq!(classify_open("桌面"), Ok(OpenKind::Folder(KnownFolder::Desktop)));
        assert_eq!(classify_open("Notepad"), Ok(OpenKind::App("Notepad".into())));
        assert_eq!(classify_open("画图"), Ok(OpenKind::App("画图".into())));
        assert!(classify_open("powershell").is_err());
        assert!(classify_open("cmd.exe").is_err());
        assert!(classify_open(r"C:\Windows\notepad.exe").is_err());
        assert!(classify_open("https://example.com").is_err());
        assert!(classify_open("..").is_err());
    }

    #[test]
    fn matches_windows_by_alias_stem_or_title() {
        assert!(window_matches("mspaint.exe", "Untitled - Paint", "画图"));
        assert!(window_matches("Notepad.exe", "notes.txt", "notepad"));
        assert!(window_matches("MyEditor.exe", "Draft - MyEditor", "Draft"));
        assert!(!window_matches("notepad.exe", "notes.txt", "calc"));
    }

    #[test]
    fn parses_overlay_commands_into_desktop_coordinates() {
        let region = [0.0, 0.0, 1920.0, 1080.0];
        let frame = [1280, 720];
        assert_eq!(parse_overlay_command("clear", region, frame), Some(OverlayAction::Clear));
        assert_eq!(
            parse_overlay_command(r#"box 100 100 200 100 "Save""#, region, frame),
            Some(OverlayAction::Mark {
                rect: [150, 150, 450, 300],
                label: "Save".into(),
            })
        );
        assert_eq!(
            parse_overlay_command(r#"answer "Line 1\nLine 2""#, region, frame),
            Some(OverlayAction::Answer("Line 1\nLine 2".into()))
        );
        assert_eq!(
            parse_overlay_command(r#"arrow 100 200 300 100 "Click""#, region, frame),
            Some(OverlayAction::Mark {
                rect: [140, 140, 460, 310],
                label: "Click".into(),
            })
        );
    }
}
