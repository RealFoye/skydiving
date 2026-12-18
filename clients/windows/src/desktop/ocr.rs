//! Read-only evidence from the selected window. Never an action or a UIA node.
use super::{clean, session::protected_field};
use freefall_client_core::protocol::AxElement;

pub const MAX_LINES: usize = 40;
const MAX_LINE_CHARS: usize = 120;

/// Match only an explicit standalone command in local mode.
pub fn requested(local: bool, task: &str) -> bool {
    local && matches!(task.trim(), "本机识字" | "本机识别文字" | "local ocr")
}

/// A model can refer to earlier OCR text even after the UIA tree fills in.
/// Force review for the rest of this task without altering saved preferences.
pub fn require_review(mode: &mut crate::agent::Mode, auto_actions: &mut bool) {
    use crate::agent::Mode;
    if *mode != Mode::Guide {
        *mode = Mode::Review;
    }
    *auto_actions = false;
}

/// Only the explicit image opt-in authorizes WGC in a shared task.
/// A sparse UIA tree or the availability of local OCR grants no new access.
pub fn shared_frame<T, E>(pictures: bool, capture: impl FnOnce() -> Result<T, E>) -> Result<Option<T>, E> {
    pictures.then(capture).transpose()
}

pub fn sparse(visible_controls: usize) -> bool {
    visible_controls < 3
}

#[derive(Debug, PartialEq, Eq)]
pub struct Evidence {
    text: String,
    // Exclusive right/bottom; pixels in the same window frame as the JPEG.
    bounds: [u32; 4],
}

impl Evidence {
    pub fn text(&self) -> &str {
        &self.text
    }

    /// A line is safe to locate only if **all** its words fit this frame.
    pub fn line(text: &str, words: impl IntoIterator<Item = [f32; 4]>, size: [u32; 2]) -> Option<Self> {
        let [width, height] = size;
        let text = text.trim();
        if text.is_empty() || !clean(text) || protected_field(text, "") {
            return None;
        }
        let mut bounds = [width, height, 0, 0];
        for [x, y, w, h] in words {
            if ![x, y, w, h].iter().all(|v| v.is_finite())
                || x < 0.
                || y < 0.
                || w <= 0.
                || h <= 0.
                || x + w > width as f32
                || y + h > height as f32
            {
                return None;
            }
            bounds[0] = bounds[0].min(x.floor() as u32);
            bounds[1] = bounds[1].min(y.floor() as u32);
            bounds[2] = bounds[2].max((x + w).ceil() as u32);
            bounds[3] = bounds[3].max((y + h).ceil() as u32);
        }
        (bounds[0] < bounds[2] && bounds[1] < bounds[3]).then(|| Self {
            text: text.chars().take(MAX_LINE_CHARS).collect(),
            bounds,
        })
    }

    pub(super) fn disabled(self, n: u32, size: [u32; 2]) -> Option<AxElement> {
        let [l, t, r, b] = self.bounds;
        (r <= size[0] && b <= size[1]).then(|| AxElement {
            n: Some(n),
            role: "OCRText".into(),
            title: Some(self.text),
            enabled: Some(false),
            x: l.into(),
            y: t.into(),
            w: (r - l).into(),
            h: (b - t).into(),
            ..Default::default()
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn controls_only_never_opens_a_capture_and_failures_do_not_retry() {
        let mut attempts = 0;
        let mut capture = || {
            attempts += 1;
            Err::<(), _>("unsafe")
        };
        assert_eq!(shared_frame(false, &mut capture), Ok(None));
        assert_eq!(shared_frame(true, &mut capture), Err("unsafe"));
        assert_eq!(attempts, 1);
    }

    #[test]
    fn local_ocr_is_an_exact_opt_in_only() {
        for task in ["本机识字", "local ocr"] {
            assert!(requested(true, task));
            assert!(!requested(false, task));
        }
        for task in ["读取窗口", "填入「本机识字」", "local ocr then send", ""] {
            assert!(!requested(true, task));
        }
        assert!((0..3).all(sparse));
        assert!(!sparse(3) && !sparse(usize::MAX));
    }

    #[test]
    fn untrusted_evidence_revokes_auto_actions_but_never_upgrades_guide() {
        use crate::agent::Mode;
        for initial in [Mode::Guide, Mode::Review, Mode::AutoFill] {
            let (mut mode, mut auto) = (initial, true);
            require_review(&mut mode, &mut auto);
            assert!(!auto);
            assert_eq!(
                mode,
                if initial == Mode::Guide {
                    Mode::Guide
                } else {
                    Mode::Review
                }
            );
        }
    }

    #[test]
    fn rejects_partial_lines_and_invalid_geometry() {
        let first = [0., 1., 8., 4.];
        let size = [10, 10];
        for bad in [
            [f32::NAN, 0., 1., 1.],
            [1., 0., f32::INFINITY, 2.],
            [1., 2., 0., 1.],
            [0., -1., 1., 1.],
            [2., 0., 9., 1.],
            [8., 9., 2., 1.01],
        ] {
            assert!(Evidence::line("example", [first, bad], size).is_none());
        }
        assert!(Evidence::line("example", [], size).is_none());
        let e = Evidence::line("example", [first, [8.1, 3., 1.8, 3.7]], size).unwrap();
        assert_eq!(e.bounds, [0, 1, 10, 7]);
        assert!(e.disabled(1, [9, 10]).is_none());
    }

    #[test]
    fn filters_secret_labels_control_characters_and_limits_unicode_by_character() {
        let make = |text: &str| Evidence::line(text, [[0., 1., 8., 4.]], [10, 10]);
        for invalid in ["", "   ", "PASS-CODE", "密 碼", "验证码", "line\nsend", "a\u{202e}b"] {
            assert!(make(invalid).is_none());
        }
        let e = make(&"中A".repeat(103)).unwrap();
        assert_eq!(e.text().chars().count(), MAX_LINE_CHARS);
    }
}
