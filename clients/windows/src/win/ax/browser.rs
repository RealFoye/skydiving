//! User-requested origin suggestion or local citation verification.
//! Never inspect history, a browser profile or arbitrary edit values.
use super::*;
use crate::desktop::Target;
use crate::research::public_origin;
use windows::Win32::System::Variant::VT_BOOL;
use windows::Win32::UI::Accessibility::{
    TreeScope_Children, UIA_DocumentControlTypeId, UIA_EditControlTypeId, UIA_ToolBarControlTypeId,
    UIA_WindowControlTypeId,
};

fn frame(image: &str, class: &str) -> bool {
    matches!(
        (image.to_ascii_lowercase().as_str(), class),
        ("chrome.exe" | "msedge.exe", "Chrome_WidgetWin_1") | ("firefox.exe", "MozillaWindowClass")
    )
}

fn bar(image: &str, id: &str) -> bool {
    matches!(
        (image.to_ascii_lowercase().as_str(), id),
        ("chrome.exe" | "msedge.exe", "addressEditBox" | "view_id_omnibox") | ("firefox.exe", "urlbar-input")
    )
}

impl WinAx {
    /// Caller must also maintain an unchanged window title and foreground
    /// owner. The returned host always needs another explicit review.
    pub fn selected_site(&self, t: &Target, live: impl Fn() -> bool) -> Option<String> {
        self.checked_browser(t, live, false).map(|(origin, _)| origin)
    }

    /// Only the explicit citation flow can inspect visible document labels.
    /// Keep the signed browser pinned across both URL reads and the text read.
    pub fn citation(&self, t: &Target, live: impl Fn() -> bool) -> Option<(String, String)> {
        self.checked_browser(t, live, true)
    }

    fn checked_browser(&self, t: &Target, live: impl Fn() -> bool, cite: bool) -> Option<(String, String)> {
        let h = probe::hwnd(t.window);
        let bound = || {
            if !live() {
                return false;
            }
            let raw = probe::raw_window(h);
            raw.pid == t.pid
                && raw.visible
                && !raw.iconic
                && !raw.cloaked
                && frame(&t.image, &raw.class)
                && probe::start_time(t.pid) == Some(t.created)
        };
        if !bound() {
            return None;
        }
        let _pin = crate::win::launch::pinned_browser(t)?;
        let first = self.bar_address(t, &live, cite)?;
        let text = if cite {
            if !bound() {
                return None;
            }
            self.citation_text(t).ok()?
        } else {
            String::new()
        };
        if !bound() || self.bar_address(t, &live, cite)? != first || !bound() {
            return None;
        }
        Some((first, text))
    }

    fn bar_address(&self, t: &Target, live: impl Fn() -> bool, cite: bool) -> Option<String> {
        // SAFETY: the selected browser's signed executable is pinned.
        // Walk only its chrome, excluding every document and child window.
        // Do not ask for any control value until a single toolbar edit with
        // a browser-specific id and a known non-password ancestry is found.
        unsafe {
            let h = probe::hwnd(t.window);
            let root = self.uia.ElementFromHandle(h).ok()?;
            if root.CurrentNativeWindowHandle().ok()? != h {
                return None;
            }
            let all = self.uia.CreateTrueCondition().ok()?;
            let mut pending = vec![(root, false, 0)];
            let mut selected = None;
            let mut count = 0;
            while let Some((element, toolbar, depth)) = pending.pop() {
                count += 1;
                if count > 320 || depth > 20 || !live() {
                    return None;
                }
                if element.CurrentProcessId().ok()? != t.pid as i32 || element.CurrentIsOffscreen().ok()?.as_bool() {
                    continue;
                }
                let ty = element.CurrentControlType().ok()?;
                if ty == UIA_DocumentControlTypeId || (depth > 0 && ty == UIA_WindowControlTypeId) {
                    continue;
                }
                let secret = element.GetCurrentPropertyValueEx(UIA_IsPasswordPropertyId, true).ok()?;
                if secret.vt() != VT_BOOL || bool::try_from(&secret) != Ok(false) {
                    continue;
                }
                if ty == UIA_EditControlTypeId {
                    if toolbar && bar(&t.image, &element.CurrentAutomationId().ok()?.to_string()) {
                        if selected.is_some() {
                            return None;
                        }
                        selected = Some(element);
                    }
                    continue;
                }
                let class = element.CurrentClassName().ok()?.to_string();
                if matches!(class.as_str(), "Chrome_RenderWidgetHostHWND" | "WebView" | "WebView2") {
                    continue;
                }
                let children = element.FindAll(TreeScope_Children, &all).ok()?;
                let n = children.Length().ok()?;
                if !(0..=160).contains(&n) || pending.len() + n as usize > 320 {
                    return None;
                }
                for i in 0..n {
                    pending.push((
                        children.GetElement(i).ok()?,
                        toolbar || ty == UIA_ToolBarControlTypeId,
                        depth + 1,
                    ));
                }
            }
            let selected = selected?;
            let secret = selected
                .GetCurrentPropertyValueEx(UIA_IsPasswordPropertyId, true)
                .ok()?;
            if !live()
                || secret.vt() != VT_BOOL
                || bool::try_from(&secret) != Ok(false)
                || selected.CurrentProcessId().ok()? != t.pid as i32
                || !selected.CurrentIsEnabled().ok()?.as_bool()
                || selected.CurrentIsOffscreen().ok()?.as_bool()
                || selected.CurrentHasKeyboardFocus().ok()?.as_bool()
                || !bar(&t.image, &selected.CurrentAutomationId().ok()?.to_string())
            {
                return None;
            }
            let raw = selected
                .GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
                .ok()?
                .CurrentValue()
                .ok()?;
            if cite {
                crate::research::citation_page(&raw.to_string())
            } else {
                public_origin(&raw.to_string()).ok()
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_fixed_browser_frames_and_toolbar_ids_qualify() {
        assert!(frame("msedge.exe", "Chrome_WidgetWin_1"));
        assert!(bar("msedge.exe", "addressEditBox"));
        assert!(bar("firefox.exe", "urlbar-input"));
        assert!(!frame("fake.exe", "Chrome_WidgetWin_1"));
        assert!(!frame("chrome.exe", "Chrome_RenderWidgetHostHWND"));
        assert!(!bar("chrome.exe", "urlbar-input"));
        assert!(!bar("msedge.exe", "Address and search bar"));
        assert!(!bar("firefox.exe", "password"));
    }
}
