//! Optional Windows.Media.Ocr on the desktop worker's WinRT MTA. No broker,
//! network, downloads, temp files or logging. Desktop support depends on
//! package identity and installed OCR languages; unavailability is normal.
use crate::desktop::ocr::{Evidence, MAX_LINES};
use crate::frame::Bgra;
use std::time::{Duration, Instant};
use windows::Graphics::Imaging::{BitmapAlphaMode, BitmapPixelFormat, SoftwareBitmap};
use windows::Media::Ocr::OcrEngine;
use windows::Storage::Streams::DataWriter;

pub struct Reader(OcrEngine);

impl Reader {
    /// Chinese recognizers also handle Latin text. Prefer one pass over
    /// stitching together conflicting or duplicated lines from two engines.
    pub fn installed() -> Option<Self> {
        let languages = OcrEngine::AvailableRecognizerLanguages().ok()?;
        for wanted in ["zh", "en"] {
            for i in 0..languages.Size().ok()? {
                let language = languages.GetAt(i).ok()?;
                let tag = language.LanguageTag().ok()?.to_string();
                if tag.split('-').next()?.eq_ignore_ascii_case(wanted)
                    && let Ok(engine) = OcrEngine::TryCreateFromLanguage(&language)
                {
                    return Some(Self(engine));
                }
            }
        }
        None
    }

    pub(super) fn recognize(&self, frame: &Bgra, active: impl Fn() -> bool) -> Option<Vec<Evidence>> {
        let max = OcrEngine::MaxImageDimension().ok()?.min(16384);
        let size = [frame.width, frame.height];
        if !active()
            || size.iter().any(|n| !(1..=max).contains(n))
            || frame.data.len() != frame.width as usize * frame.height as usize * 4
        {
            return None;
        }
        let writer = DataWriter::new().ok()?;
        writer.WriteBytes(&frame.data).ok()?;
        let bitmap = SoftwareBitmap::CreateCopyWithAlphaFromBuffer(
            &writer.DetachBuffer().ok()?,
            BitmapPixelFormat::Bgra8,
            frame.width as i32,
            frame.height as i32,
            BitmapAlphaMode::Ignore,
        )
        .ok()?;
        if !active() {
            return None;
        }
        let op = self.0.RecognizeAsync(&bitmap).ok()?;
        let deadline = Instant::now() + Duration::from_secs(4);
        // AsyncStatus.Started = 0. Do not indefinitely join a stalled engine.
        while op.Status().ok()?.0 == 0 {
            if !active() || Instant::now() >= deadline {
                let _ = op.Cancel();
                return None;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let lines = op.GetResults().ok()?.Lines().ok()?;
        let mut out = Vec::new();
        for i in 0..lines.Size().ok()?.min(100) {
            if !active() {
                return None;
            }
            let line = lines.GetAt(i).ok()?;
            let words = line.Words().ok()?;
            let n = words.Size().ok()?;
            if !(1..=200).contains(&n) {
                continue;
            }
            let mut rects = Vec::with_capacity(n as usize);
            for j in 0..n {
                let r = words.GetAt(j).ok()?.BoundingRect().ok()?;
                rects.push([r.X, r.Y, r.Width, r.Height]);
            }
            if let Some(e) = Evidence::line(&line.Text().ok()?.to_string(), rects, size) {
                out.push(e);
                if out.len() == MAX_LINES {
                    break;
                }
            }
        }
        active().then_some(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::Win32::Graphics::Gdi::*;
    use windows::Win32::System::WinRT::{RO_INIT_MULTITHREADED, RoInitialize, RoUninitialize};
    use windows::core::w;

    /// A top-down, memory-only DIB. No window, display DC, file or capture API.
    fn pattern() -> Bgra {
        let mut image = Bgra::black(760, 200);
        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: image.width as i32,
                biHeight: -(image.height as i32),
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        let mut pixels = std::ptr::null_mut();
        // SAFETY: the memory DC selects our own DIB until GDI has finished.
        // The allocation is four bytes per pixel, without row padding.
        unsafe {
            let dc = CreateCompatibleDC(None);
            assert!(!dc.is_invalid());
            let dib = CreateDIBSection(None, &info, DIB_RGB_COLORS, &mut pixels, None, 0).unwrap();
            assert!(!pixels.is_null());
            pixels.write_bytes(255, image.data.len());
            let font = CreateFontW(
                -52,
                0,
                0,
                0,
                FW_NORMAL.0 as i32,
                0,
                0,
                0,
                DEFAULT_CHARSET,
                OUT_DEFAULT_PRECIS,
                CLIP_DEFAULT_PRECIS,
                DEFAULT_QUALITY,
                0,
                w!("Microsoft YaHei"),
            );
            assert!(!font.is_invalid());
            let old_bitmap = SelectObject(dc, dib.into());
            let old_font = SelectObject(dc, font.into());
            for (y, text) in [(20, "本机文字识别测试"), (110, "Windows Test 2026")] {
                assert!(TextOutW(dc, 24, y, &text.encode_utf16().collect::<Vec<_>>()).as_bool());
            }
            assert!(GdiFlush().as_bool());
            std::ptr::copy_nonoverlapping(pixels.cast::<u8>(), image.data.as_mut_ptr(), image.data.len());
            SelectObject(dc, old_font);
            SelectObject(dc, old_bitmap);
            let _ = DeleteObject(font.into());
            let _ = DeleteObject(dib.into());
            let _ = DeleteDC(dc);
        }
        for px in image.data.chunks_exact_mut(4) {
            px[3] = 255;
        }
        image
    }

    #[test]
    #[ignore = "requires an available Windows Chinese or English OCR recognizer"]
    fn synthetic_ocr() {
        // SAFETY: dedicated test thread, all WinRT objects dropped before teardown.
        unsafe { RoInitialize(RO_INIT_MULTITHREADED).unwrap() };
        {
            let image = pattern();
            let reader = Reader::installed().expect("no supported Windows OCR recognizer");
            let language = reader
                .0
                .RecognizerLanguage()
                .unwrap()
                .LanguageTag()
                .unwrap()
                .to_string();
            assert!(reader.recognize(&image, || false).is_none());
            let lines = reader.recognize(&image, || true).expect("OCR unavailable");
            let compact = lines
                .iter()
                .flat_map(|e| e.text().chars())
                .filter(|c| !c.is_whitespace())
                .collect::<String>()
                .to_ascii_lowercase();
            let english = compact.contains("windows") && compact.contains("2026");
            let chinese = compact.contains("文字识别");
            eprintln!(
                "language={language}, lines={}, english={english}, chinese={chinese}",
                lines.len()
            );
            assert!(english);
            if language.starts_with("zh") {
                assert!(chinese);
            }
        }
        unsafe { RoUninitialize() };
    }
}
