//! Paint into a private, bounded bitmap first. Copy out to our window only.
//! No screen DC or captured pixels are used here.
use super::*;
use desktop::guide::{CARD_WIDTH, Kind, Side, scale};
use windows::Win32::Foundation::SIZE;

pub(super) const KEY: COLORREF = COLORREF(0x00ff00ff);
const WHITE: COLORREF = COLORREF(0x00ffffff);
const INK: COLORREF = COLORREF(0x00312216);
const ACCENT: COLORREF = COLORREF(0x00d8ef55);

pub(super) struct Image {
    dc: HDC,
    bitmap: HBITMAP,
    original: HGDIOBJ,
    w: i32,
    h: i32,
}

impl Drop for Image {
    fn drop(&mut self) {
        // SAFETY: private DC and bitmap, restored before disposal.
        unsafe {
            SelectObject(self.dc, self.original);
            let _ = DeleteObject(self.bitmap.into());
            let _ = DeleteDC(self.dc);
        }
    }
}

impl Image {
    fn new(w: i32, h: i32) -> Option<Self> {
        if w <= 0 || h <= 0 || w.checked_mul(h)? > 4_194_304 {
            return None;
        }
        unsafe {
            let dc = CreateCompatibleDC(None);
            if dc.0.is_null() {
                return None;
            }
            let bitmap = CreateBitmap(w, h, 1, 32, None);
            let original = SelectObject(dc, bitmap.into());
            if bitmap.0.is_null() || original.0.is_null() {
                let _ = DeleteObject(bitmap.into());
                let _ = DeleteDC(dc);
                return None;
            }
            let image = Self {
                dc,
                bitmap,
                original,
                w,
                h,
            };
            let key = CreateSolidBrush(KEY);
            let filled = !key.0.is_null() && FillRect(dc, &as_rect([0, 0, w, h]), key) != 0;
            let _ = DeleteObject(key.into());
            filled.then_some(image)
        }
    }

    pub(super) fn copy_to(&self, dc: HDC) -> bool {
        // SAFETY: destination is the BeginPaint DC of our owned window.
        unsafe { !dc.0.is_null() && BitBlt(dc, 0, 0, self.w, self.h, Some(self.dc), 0, 0, SRCCOPY).is_ok() }
    }

    fn font<T>(&self, size: i32, weight: i32, draw: impl FnOnce(HDC) -> Option<T>) -> Option<T> {
        // SAFETY: scope the selected font to these synchronous calls.
        unsafe {
            let font = CreateFontW(
                -size,
                0,
                0,
                0,
                weight,
                0,
                0,
                0,
                DEFAULT_CHARSET,
                OUT_DEFAULT_PRECIS,
                CLIP_DEFAULT_PRECIS,
                ANTIALIASED_QUALITY,
                0,
                w!("Microsoft YaHei UI"),
            );
            if font.0.is_null() {
                return None;
            }
            let old = SelectObject(self.dc, font.into());
            let result = if old.0.is_null() {
                None
            } else {
                let _ = SetBkMode(self.dc, TRANSPARENT);
                let result = draw(self.dc);
                SelectObject(self.dc, old);
                result
            };
            let _ = DeleteObject(font.into());
            result
        }
    }

    fn silhouette(&self, plan: Plan, thickness: i32, color: COLORREF, fill: Option<COLORREF>) -> Option<()> {
        let px = |n| scale(n, plan.dpi);
        let d = px(3);
        let (w, h) = (self.w, self.h);
        // SAFETY: draw with bounded coordinates relative to the private DC.
        unsafe {
            let pen = CreatePen(PS_SOLID, px(thickness), color);
            let brush = fill.map(|c| CreateSolidBrush(c));
            let old_pen = SelectObject(self.dc, pen.into());
            let old_brush = SelectObject(
                self.dc,
                brush.map(Into::into).unwrap_or_else(|| GetStockObject(HOLLOW_BRUSH)),
            );
            let drawn = !old_pen.0.is_null()
                && !old_brush.0.is_null()
                && match plan.kind {
                    Kind::Circle | Kind::Step(_) => Ellipse(self.dc, d, d, w - d, h - d),
                    Kind::Box => RoundRect(self.dc, d, d, w - d, h - d, px(8), px(8)),
                    Kind::Card { .. } => RoundRect(self.dc, d, d, w - d, h - d, px(18), px(18)),
                    Kind::Arrow => {
                        let points =
                            [(22, 3), (40, 23), (29, 23), (29, 40), (15, 40), (15, 23), (4, 23)].map(|(x, y)| {
                                let (x, y) = match plan.side {
                                    Side::Below => (x, y),
                                    Side::Above => (x, 44 - y),
                                    Side::Right => (y, x),
                                    Side::Left => (44 - y, x),
                                };
                                POINT { x: px(x), y: px(y) }
                            });
                        Polygon(self.dc, &points)
                    }
                }
                .as_bool();
            SelectObject(self.dc, old_brush);
            SelectObject(self.dc, old_pen);
            if let Some(brush) = brush {
                let _ = DeleteObject(brush.into());
            }
            let _ = DeleteObject(pen.into());
            drawn.then_some(())
        }
    }
}

fn extent(dc: HDC, s: &[u16]) -> Option<SIZE> {
    let mut size = SIZE::default();
    // SAFETY: bounded single-line UTF-16, private selected font.
    unsafe { GetTextExtentPoint32W(dc, s, &mut size).as_bool().then_some(size) }
}

fn label(dc: HDC, s: &str, area: Bounds, ink: COLORREF, align: DRAW_TEXT_FORMAT) -> Option<()> {
    let mut units: Vec<_> = s.encode_utf16().collect();
    let size = extent(dc, &units)?;
    if size.cx > area[2] - area[0] || size.cy > area[3] - area[1] {
        return None;
    }
    // SAFETY: never process accelerators, escapes, formatting or links.
    unsafe {
        let _ = SetTextColor(dc, ink);
        (DrawTextW(
            dc,
            &mut units,
            &mut as_rect(area),
            align | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
        ) > 0)
            .then_some(())
    }
}

fn wrap(text: &str, dpi: u32) -> Option<Vec<String>> {
    let px = |n| scale(n, dpi);
    Image::new(1, 1)?.font(px(15), 500, |dc| {
        let mut lines = Vec::new();
        let mut start = text;
        while !start.is_empty() {
            let mut end = 0;
            let mut space = None;
            for (i, c) in start.char_indices() {
                let next = i + c.len_utf8();
                let units: Vec<_> = start[..next].encode_utf16().collect();
                if extent(dc, &units)?.cx > px(CARD_WIDTH) - 2 * px(15) {
                    if let Some(last) = space {
                        end = last;
                    }
                    break;
                }
                if c == ' ' {
                    space = Some(next);
                }
                end = next;
            }
            if end == 0 || lines.len() >= 6 {
                return None;
            }
            lines.push(start[..end].trim_end().to_owned());
            start = start[end..].trim_start();
        }
        (!lines.is_empty()).then_some(lines)
    })
}

pub(super) fn prepare(frame: Bounds, anchor: Bounds, shape: Option<&Guide>, dpi: u32) -> Option<(Plan, Image)> {
    if !(96..=480).contains(&dpi) {
        return None;
    }
    let px = |n| scale(n, dpi);
    let mut lines = Vec::new();
    let kind = match shape {
        None | Some(Guide::Box(_)) => Kind::Box,
        Some(Guide::Circle(_)) => Kind::Circle,
        Some(Guide::Arrow(_)) => Kind::Arrow,
        Some(Guide::Step { number, .. }) => Kind::Step(*number),
        Some(Guide::Card { text, .. }) => {
            lines = wrap(text, dpi)?;
            Kind::Card {
                height: px(45) + lines.len() as i32 * px(23),
            }
        }
        Some(Guide::Clear) => return None,
    };
    let existing = MARKS.with(|marks| {
        marks
            .borrow()
            .values()
            .filter(|mark| !mark.retired.get())
            .map(|mark| mark.plan)
            .collect::<Vec<_>>()
    });
    let plan = Plan::arrange(frame, anchor, kind, dpi, &existing)?;
    let [l, t, r, b] = plan.area;
    let (w, h) = (r - l, b - t);
    let image = Image::new(w, h)?;
    match kind {
        Kind::Box | Kind::Circle => {
            image.silhouette(plan, 5, INK, None)?;
            image.silhouette(plan, 3, ACCENT, None)?;
        }
        Kind::Arrow => image.silhouette(plan, 2, INK, Some(ACCENT))?,
        Kind::Step(number) => {
            image.silhouette(plan, 2, WHITE, Some(INK))?;
            image.font(px(15), 700, |dc| {
                label(dc, &number.to_string(), [0, 0, w, h], ACCENT, DT_CENTER)
            })?;
        }
        Kind::Card { .. } => {
            image.silhouette(plan, 2, ACCENT, Some(INK))?;
            image.font(px(13), 600, |dc| {
                label(
                    dc,
                    tr("Skydiving · AI 指引", "Skydiving · AI guide"),
                    [px(15), px(8), w - px(15), px(30)],
                    ACCENT,
                    DT_LEFT,
                )
            })?;
            image.font(px(15), 500, |dc| {
                for (i, line) in lines.iter().enumerate() {
                    let top = px(32) + i as i32 * px(23);
                    label(dc, line, [px(15), top, w - px(15), top + px(23)], WHITE, DT_LEFT)?;
                }
                Some(())
            })?;
        }
    }
    Some((plan, image))
}

#[cfg(test)]
mod tests {
    use super::*;

    // These pixels belong exclusively to the 32-bit memory bitmap we drew.
    fn sample(image: &Image, x: i32, y: i32) -> COLORREF {
        assert!((0..image.w).contains(&x) && (0..image.h).contains(&y));
        unsafe { GetPixel(image.dc, x, y) }
    }

    #[test]
    fn private_bitmaps_have_transparent_interiors_arrows_and_bilingual_labels() {
        let frame = [-1200, -900, 1200, 900];
        let anchor = [-150, -70, 150, 70];
        for dpi in [96, 120, 144, 192] {
            let px = |n| scale(n, dpi);
            for line in [
                "box #1",
                "highlight #1",
                "circle #1",
                "step 99 #1",
                "arrow #1",
                "answer #1 \"Ready for review\"",
                "card #1 \"请先核对窗口内容，确认后再继续\"",
            ] {
                let shape = Guide::parse(line).unwrap();
                let (plan, image) = prepare(frame, anchor, Some(&shape), dpi).unwrap();
                let (x, y) = (image.w / 2, image.h / 2);
                assert_eq!(sample(&image, 0, 0), KEY);
                match plan.kind {
                    Kind::Box | Kind::Circle => {
                        assert_eq!(sample(&image, x, y), KEY);
                        assert_eq!(sample(&image, x, px(3)), ACCENT);
                        if plan.kind == Kind::Circle {
                            assert_eq!(sample(&image, px(4), px(4)), KEY);
                        }
                    }
                    Kind::Arrow => {
                        assert_eq!(sample(&image, x, y), ACCENT);
                        assert_eq!(sample(&image, px(5), px(5)), KEY);
                    }
                    Kind::Step(_) => {
                        assert_eq!(sample(&image, x, px(6)), INK);
                        assert!((px(8)..px(26)).any(|i| (px(10)..px(24)).any(|j| sample(&image, i, j) == ACCENT)));
                    }
                    Kind::Card { .. } => {
                        assert_eq!(sample(&image, px(9), y), INK);
                        assert!((px(15)..px(185)).any(|i| (px(8)..px(30)).any(|j| sample(&image, i, j) == ACCENT)));
                        assert!((px(15)..px(185)).any(|i| (px(32)..px(55)).any(|j| sample(&image, i, j) == WHITE)));
                    }
                }
            }
        }
    }

    #[test]
    fn long_text_wraps_without_a_truncated_final_line() {
        let frame = [0, 0, 1200, 900];
        for text in ["测".repeat(80), "W".repeat(80), "Check the result first".into()] {
            let shape = Guide::Card {
                n: 1,
                text: text.clone(),
            };
            let lines = wrap(&text, 144).unwrap();
            assert_eq!(lines.concat(), text);
            let (plan, _) = prepare(frame, [0, 0, 120, 32], Some(&shape), 144).unwrap();
            assert!(plan.area[1] > plan.anchor[3]);
        }
    }

    #[test]
    fn arrow_rotates_toward_the_anchor_on_all_four_sides() {
        for (anchor, side) in [
            ([70, 0, 130, 38], Side::Below),
            ([70, 82, 130, 120], Side::Above),
            ([0, 42, 50, 78], Side::Right),
            ([150, 42, 200, 78], Side::Left),
        ] {
            let (plan, image) = prepare([0, 0, 200, 120], anchor, Some(&Guide::Arrow(1)), 96).unwrap();
            assert_eq!(plan.side, side);
            let (tip, base) = match side {
                Side::Above => ((22, 36), (11, 10)),
                Side::Below => ((22, 8), (11, 34)),
                Side::Right => ((8, 22), (34, 11)),
                Side::Left => ((36, 22), (10, 11)),
            };
            assert_eq!(sample(&image, tip.0, tip.1), ACCENT);
            assert_eq!(sample(&image, base.0, base.1), KEY);
        }
    }
}
