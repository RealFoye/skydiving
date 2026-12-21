//! The generic parser and Guide never accept a real pen stroke.
use super::*;

pub(super) fn canvas(app: &str) -> bool {
    matches!(
        app.to_ascii_lowercase().as_str(),
        "mspaint.exe" | "photoshop.exe" | "krita.exe" | "paintdotnet.exe" | "inkscape.exe" | "whiteboard.exe"
    )
}

impl<T: Transport> WindowClient<T> {
    pub fn painting_request(app: &str, goal: &str) -> bool {
        let goal = goal.to_lowercase();
        canvas(app)
            && ![
                "不要画",
                "不用画",
                "别画",
                "不画",
                "don't draw",
                "do not draw",
                "never draw",
                "插入图片",
                "png",
            ]
            .iter()
            .any(|s| goal.contains(s))
            && ([
                "画笔", "绘制", "手绘", "涂鸦", "画一", "画个", "画小", "画出", "画上", "画棵", "画只", "画树", "画圆",
                "画红", "画蓝", "画绿", "画黑",
            ]
            .iter()
            .any(|s| goal.contains(s))
                || goal
                    .split(|c: char| !c.is_ascii_alphabetic())
                    .any(|s| matches!(s, "draw" | "sketch" | "paint")))
    }

    /// The caller has already obtained image and visual-takeover permission
    /// for exactly this window. A new per-line permit remains mandatory.
    pub fn begin_painting(pipe: T, app: &str) -> Result<Self, String> {
        Self::open(pipe, app, Mode::Background, true, None, Feature::Strokes)
    }

    pub fn operation(&self, raw: &str) -> Result<Line, String> {
        if self.strokes
            && let Some(tail) = raw.strip_prefix("drag ")
            && tail.split_ascii_whitespace().take(5).count() == 5
        {
            if raw.len() > 3200 || tail.bytes().any(|b| !b.is_ascii_digit() && b != b' ') {
                return Err("invalid stroke".into());
            }
            let coords = tail
                .split_ascii_whitespace()
                .take(401)
                .map(|part| part.parse::<i64>().map_err(|_| "invalid coordinate"))
                .collect::<Result<Vec<_>, _>>()?;
            if !(6..=400).contains(&coords.len()) || coords.len() % 2 != 0 {
                return Err("invalid stroke length".into());
            }
            let points = coords.chunks_exact(2).map(|p| [p[0], p[1]]).collect::<Vec<_>>();
            if points
                .iter()
                .any(|&[x, y]| !(0..i64::from(self.size[0])).contains(&x) || !(0..i64::from(self.size[1])).contains(&y))
                || points.iter().all(|p| p == &points[0])
            {
                return Err("stroke outside frame or empty".into());
            }
            return Ok(Line::Stroke { points });
        }
        lines::parse(raw)
    }
}
