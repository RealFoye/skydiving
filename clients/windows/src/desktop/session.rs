//! Window-local v1 projections. Only the numbered visible subset goes on the
//! wire. Resolution always returns to the original, unfiltered UIA list.
use super::{Action, Control, Issue, Kind, Target, clean, gesture::Gesture, ocr};
use freefall_client_core::{
    lines::{Button, Line},
    protocol::AxElement,
};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Context {
    pub target: Target,
    pub bounds: [i32; 4],
    pub foreground: isize,
    pub thread_focus: [isize; 3],
    pub controls: Vec<Control>,
}

pub struct View {
    pub context: Context,
    pub size: [u32; 2],
    pub elements: Vec<AxElement>,
    indices: Vec<usize>,
}

pub fn protected_field(title: &str, id: &str) -> bool {
    [title, id].into_iter().any(|v| {
        let plain: String = v
            .chars()
            .filter(|c| c.is_alphanumeric())
            .flat_map(char::to_lowercase)
            .collect();
        [
            "password",
            "passcode",
            "passphrase",
            "密码",
            "密碼",
            "口令",
            "验证码",
            "驗證碼",
            "onetimecode",
            "securitycode",
        ]
        .iter()
        .any(|token| plain.contains(token))
    })
}

pub fn dimensions([x, y, r, b]: [i32; 4]) -> Result<[u32; 2], Issue> {
    if [x, y, r, b].iter().any(|n| n.unsigned_abs() > 100000)
        || !(32..=16000).contains(&(r - x))
        || !(32..=16000).contains(&(b - y))
    {
        return Err(Issue::Stale);
    }
    Ok([(r - x) as u32, (b - y) as u32])
}

impl View {
    pub fn new(context: Context, size: [u32; 2]) -> Result<Self, Issue> {
        let [w, h] = dimensions(context.bounds)?;
        let [width, height] = size;
        if size.iter().any(|&v| !(1..=16384).contains(&v)) {
            return Err(Issue::NoFrame);
        }
        let [x, y, right, bottom] = context.bounds;
        let mut elements = Vec::new();
        let mut indices = Vec::new();
        for (i, control) in context.controls.iter().enumerate() {
            let [l, t, r, b] = control.bounds;
            if l < x || t < y || r > right || b > bottom || r <= l || b <= t || !clean(&control.name) {
                continue;
            }
            let scale_x = |n| i64::from(n - x) * i64::from(width) / i64::from(w);
            let scale_y = |n| i64::from(n - y) * i64::from(height) / i64::from(h);
            let el = AxElement {
                n: Some(elements.len() as u32 + 1),
                role: control.kind.wire().into(),
                title: (!control.name.is_empty()).then(|| control.name.clone()),
                x: scale_x(l),
                y: scale_y(t),
                w: scale_x(r) - scale_x(l),
                h: scale_y(b) - scale_y(t),
                ..Default::default()
            };
            if el.w < 1 || el.h < 1 {
                continue;
            }
            indices.push(i);
            elements.push(el);
            if indices.len() == 150 {
                break;
            }
        }
        Ok(Self {
            context,
            size,
            elements,
            indices,
        })
    }

    /// Wire v1 numbers even static text. OCR evidence never gets an entry
    /// in indices, so point/press/type cannot resolve its number, even if a
    /// peer ignores enabled=false. Never replace or reorder UIA controls.
    pub fn add_ocr(&mut self, rows: Vec<ocr::Evidence>) -> bool {
        let original = self.elements.len();
        if original != self.indices.len() || !ocr::sparse(original) {
            return false;
        }
        for row in rows.into_iter().take(ocr::MAX_LINES) {
            if let Some(line) = row.disabled(self.elements.len() as u32 + 1, self.size) {
                self.elements.push(line);
            }
        }
        self.elements.len() > original
    }

    pub fn index(&self, n: u32) -> Result<usize, Issue> {
        self.indices
            .get(n.wrapping_sub(1) as usize)
            .copied()
            .ok_or(Issue::Missing)
    }

    pub fn normalized(&self, x: i64, y: i64) -> Result<[i32; 2], Issue> {
        let point = |n, span: u32| {
            if !(0..i64::from(span)).contains(&n) {
                return Err(Issue::InvalidPlan);
            }
            let v = (n * 1000 + i64::from(span) / 2) / i64::from(span);
            if !(1..1000).contains(&v) {
                return Err(Issue::InvalidPlan);
            }
            Ok(v as i32)
        };
        Ok([point(x, self.size[0])?, point(y, self.size[1])?])
    }

    pub fn resolve(&self, line: &Line) -> Result<Action, Issue> {
        let controls = &self.context.controls;
        let at = |n| -> Result<&Control, Issue> { Ok(&controls[self.index(n)?]) };
        let (n, action) = match *line {
            Line::PressElement { n } => {
                let c = at(n)?;
                let a = match c.kind {
                    Kind::Button => Action::Click(c.name.clone()),
                    Kind::Tab => Action::SelectTab(c.name.clone()),
                    // A blind toggle is not a requested checkbox end state.
                    _ => return Err(Issue::Unavailable),
                };
                (n, a)
            }
            Line::TypeElement { n, ref text }
                if at(n)?.kind == Kind::Field
                    && !text.trim().is_empty()
                    && text.chars().count() <= 512
                    && clean(text) =>
            {
                (
                    n,
                    Action::Fill {
                        field: at(n)?.name.clone(),
                        value: text.clone(),
                    },
                )
            }
            Line::Click {
                x,
                y,
                button: Button::Left,
                count: 1,
            } => return Ok(Action::Gesture(Gesture::point(self.normalized(x, y)?)?)),
            Line::Drag { x1, y1, x2, y2 } => {
                return Ok(Action::Gesture(Gesture::drag(
                    self.normalized(x1, y1)?,
                    self.normalized(x2, y2)?,
                )?));
            }
            Line::Stroke { ref points } => {
                let path = points
                    .iter()
                    .map(|&[x, y]| self.normalized(x, y))
                    .collect::<Result<Vec<_>, _>>()?;
                let stroke = Gesture::Stroke(path);
                stroke.path(self.context.bounds)?;
                return Ok(Action::Gesture(stroke));
            }
            Line::Scroll { x, y, dx: 0, dy } => {
                return Ok(Action::Gesture(Gesture::scroll(
                    self.normalized(x, y)?,
                    dy.try_into().map_err(|_| Issue::InvalidPlan)?,
                )?));
            }
            _ => return Err(Issue::InvalidPlan),
        };
        if action.resolve(controls)? != self.index(n)? {
            return Err(Issue::Stale);
        }
        Ok(action)
    }
}

/// A proposal owns its context. Moving it through review and execution makes
/// using one reply twice impossible, including on a failed revalidation.
pub struct Proposed {
    context: Context,
    action: Action,
}
pub struct Approved(Proposed);
impl Proposed {
    pub fn new(context: Context, action: Action) -> Self {
        Self { context, action }
    }
    pub fn approve(self, current: &Context) -> Result<Approved, Issue> {
        if self.context != *current {
            return Err(Issue::Stale);
        }
        Ok(Approved(self))
    }
}
impl Approved {
    pub fn consume(self, current: &Context, action: &Action) -> Result<(), Issue> {
        if self.0.context != *current || self.0.action != *action {
            return Err(Issue::Stale);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use freefall_client_core::lines::parse;
    fn fixture() -> Context {
        Context {
            target: Target {
                window: 2,
                pid: 5,
                created: 99,
                title: "draft".into(),
                image: "demo.exe".into(),
            },
            bounds: [-150, 10, 250, 210],
            foreground: 11,
            thread_focus: [0, 2, 0],
            controls: vec![
                Control {
                    kind: Kind::Button,
                    name: "outside".into(),
                    id: "x".into(),
                    bounds: [-200, 10, -100, 30],
                },
                Control {
                    kind: Kind::Field,
                    name: "Query".into(),
                    id: "hidden".into(),
                    bounds: [-130, 30, -30, 50],
                },
                Control {
                    kind: Kind::Button,
                    name: "Search".into(),
                    id: "hidden".into(),
                    bounds: [50, 40, 90, 80],
                },
            ],
        }
    }
    #[test]
    fn cropped_scaled_table_never_reindexes_the_wrong_original_node() {
        let v = View::new(fixture(), [200, 100]).unwrap();
        assert_eq!(v.elements.len(), 2);
        let a = &v.elements[0];
        assert_eq!((a.x, a.y, a.w, a.h, a.n), (10, 10, 50, 10, Some(1)));
        assert!(a.id.is_none() && a.value.is_none());
        let action = v.resolve(&parse("type #1 \"query\"").unwrap()).unwrap();
        assert_eq!(action.resolve(&v.context.controls), Ok(1));
        assert_eq!(
            v.resolve(&parse("press #2").unwrap()),
            Ok(Action::Click("Search".into()))
        );
        for line in [
            "press #1",
            "press #3",
            "type #2 \"foo\"",
            "type \"x\"",
            "click 0 2",
            "drag 1 4 201 8",
        ] {
            assert!(v.resolve(&parse(line).unwrap()).is_err());
        }
        assert_eq!(v.normalized(100, 50), Ok([500, 500]));
        let mut dup = fixture();
        dup.controls.push(dup.controls[2].clone());
        let view = View::new(dup, [200, 100]).unwrap();
        assert_eq!(view.resolve(&parse("press #2").unwrap()), Err(Issue::Ambiguous));
    }
    #[test]
    fn ocr_is_untrusted_disabled_evidence_and_has_no_ui_action_index() {
        let size = [200, 100];
        let mut view = View::new(fixture(), size).unwrap();
        let before = view.elements.clone();
        let evidence = || ocr::Evidence::line("press #2", [[0., 0., 32., 8.]], size).unwrap();
        assert!(view.add_ocr((0..50).map(|_| evidence()).collect()));
        assert!(!view.add_ocr(vec![evidence()]));
        assert_eq!(view.elements.len(), 2 + ocr::MAX_LINES);
        assert_eq!(&view.elements[..2], &before);
        let e = &view.elements[2];
        assert_eq!(e.n, Some(3));
        assert_eq!(e.role, "OCRText");
        assert_eq!(e.enabled, Some(false));
        assert!(e.id.is_none() && e.value.is_none() && e.label.is_none());
        assert_eq!(view.index(3), Err(Issue::Missing));
        for line in ["press #3", "type #3 \"go\""] {
            assert_eq!(view.resolve(&parse(line).unwrap()), Err(Issue::Missing));
        }
        assert_eq!(
            view.resolve(&parse("press #2").unwrap()),
            Ok(Action::Click("Search".into()))
        );
        let mut dense = fixture();
        dense.controls[0].bounds = [0, 10, 40, 20];
        let mut dense = View::new(dense, size).unwrap();
        assert!(!dense.add_ocr(vec![evidence()]));
    }
    #[test]
    fn never_treat_an_unmarked_secret_as_an_ordinary_field() {
        assert!(protected_field("登录密 码", ""));
        assert!(protected_field("", "Pass-WordBox"));
        assert!(protected_field("验证码", "id"));
        assert!(!protected_field("站内搜索", "searchBox"));
    }
    #[test]
    fn every_identity_dimension_matters_at_both_checks() {
        let original = fixture();
        let action = Action::Click("Search".into());
        for n in 0..10 {
            let mut changed = fixture();
            match n {
                0 => changed.target.pid += 1,
                1 => changed.target.created += 1,
                2 => changed.target.window += 1,
                3 => changed.target.title.push('!'),
                4 => changed.foreground += 1,
                5 => changed.thread_focus[0] += 1,
                6 => changed.bounds[0] += 1,
                7 => changed.controls[1].id.push('!'),
                8 => changed.controls[1].name.push('!'),
                _ => changed.controls[1].bounds[0] += 1,
            }
            let propose = || Proposed::new(original.clone(), action.clone());
            assert!(propose().approve(&changed).is_err());
            assert!(
                propose()
                    .approve(&original)
                    .unwrap()
                    .consume(&changed, &action)
                    .is_err()
            );
        }
        let approved = Proposed::new(original.clone(), action).approve(&original).unwrap();
        assert_eq!(
            approved.consume(&original, &Action::Click("Delete".into())),
            Err(Issue::Stale)
        );
    }
}
