//! Narrow view for the writer. Reuse WinAx's COM session and cache, but
//! bind exactly one HWND. Never collect the values of surrounding fields.
use super::*;
use crate::desktop::session::protected_field;
use crate::desktop::{self, Control, Issue, Kind, Target};
use windows::Win32::System::Variant::{VARIANT, VT_BOOL};
use windows::Win32::UI::Accessibility::{
    IUIAutomationElementArray, UIA_AppBarControlTypeId, UIA_ButtonControlTypeId, UIA_CheckBoxControlTypeId,
    UIA_CustomControlTypeId, UIA_EditControlTypeId, UIA_HyperlinkControlTypeId, UIA_IsOffscreenPropertyId,
    UIA_NativeWindowHandlePropertyId, UIA_TabItemControlTypeId, UIA_WindowControlTypeId,
};
use windows::core::Interface;

/// Reject unsupported (UIA would otherwise synthesize false), malformed or
/// unknown values. A custom control does not identify its input semantics.
fn explicit_password(value: &VARIANT) -> Option<bool> {
    if value.vt() != VT_BOOL {
        return None;
    }
    bool::try_from(value).ok()
}

fn plain_node(ty: i32, password: &VARIANT) -> bool {
    (UIA_ButtonControlTypeId.0..=UIA_AppBarControlTypeId.0).contains(&ty)
        && ty != UIA_CustomControlTypeId.0
        && explicit_password(password) == Some(false)
}

impl WinAx {
    /// A missing UIA property is not evidence that a field is safe.
    /// Ask the provider to omit UIA's synthesized default in both paths.
    pub(super) fn cached_password(node: &IUIAutomationElement) -> Option<bool> {
        // SAFETY: the caller holds the cached element in its COM apartment.
        let value = unsafe { node.GetCachedPropertyValueEx(UIA_IsPasswordPropertyId, true) }.ok()?;
        explicit_password(&value)
    }

    pub fn current_password(node: &IUIAutomationElement) -> Option<bool> {
        // SAFETY: the caller owns the live reference in this COM apartment.
        let value = unsafe { node.GetCurrentPropertyValueEx(UIA_IsPasswordPropertyId, true) }.ok()?;
        explicit_password(&value)
    }

    pub fn single() -> Result<Self, Issue> {
        let session = Self::new().map_err(|_| Issue::Unavailable)?;
        unsafe { session.cache.AddProperty(UIA_IsOffscreenPropertyId) }.map_err(|_| Issue::Unavailable)?;
        Ok(session)
    }
    /// Check *all* cached descendants before and after imaging, even those
    /// filtered out of the actionable list. Unknown password flags, an
    /// incomplete subtree, another process or an embedded dialog stop sharing.
    pub fn picture_safe(&self, t: &Target) -> Result<(), Issue> {
        let h = probe::hwnd(t.window);
        if probe::pid_of(h) != t.pid || probe::start_time(t.pid) != Some(t.created) {
            return Err(Issue::Stale);
        }
        let mut children_to_check = probe::picture_children(h, t.pid).ok_or(Issue::NoFrame)?;
        // SAFETY: the cache is for this HWND's subtree only. A successful
        // GetCachedChildren with a null array is a leaf, not a failed query.
        unsafe {
            let cache = self.cache.Clone().map_err(|_| Issue::NoFrame)?;
            cache
                .AddProperty(UIA_NativeWindowHandlePropertyId)
                .map_err(|_| Issue::NoFrame)?;
            cache
                .SetTreeFilter(&self.uia.RawViewCondition().map_err(|_| Issue::NoFrame)?)
                .map_err(|_| Issue::NoFrame)?;
            let root = self
                .uia
                .ElementFromHandleBuildCache(h, &cache)
                .map_err(|_| Issue::NoFrame)?;
            if root.CurrentNativeWindowHandle().ok() != Some(h) {
                return Err(Issue::Stale);
            }
            let mut stack = vec![(root, 0)];
            let mut count = 0;
            while let Some((node, depth)) = stack.pop() {
                count += 1;
                if count > MAX_NODES || depth > MAX_DEPTH || node.CachedProcessId().ok() != Some(t.pid as i32) {
                    return Err(Issue::NoFrame);
                }
                let ty = node.CachedControlType().map_err(|_| Issue::NoFrame)?;
                let password = node
                    .GetCachedPropertyValueEx(UIA_IsPasswordPropertyId, true)
                    .map_err(|_| Issue::NoFrame)?;
                if !plain_node(ty.0, &password)
                    || (ty == UIA_WindowControlTypeId && depth > 0)
                    || protected_field(
                        &node.CachedName().map_err(|_| Issue::NoFrame)?.to_string(),
                        &node.CachedAutomationId().map_err(|_| Issue::NoFrame)?.to_string(),
                    )
                {
                    return Err(Issue::NoFrame);
                }
                if let Ok(window) = node.CachedNativeWindowHandle() {
                    children_to_check.remove(&(window.0 as isize));
                }
                let mut raw = std::ptr::null_mut();
                (Interface::vtable(&node).GetCachedChildren)(node.as_raw(), &mut raw)
                    .ok()
                    .map_err(|_| Issue::NoFrame)?;
                if raw.is_null() {
                    continue;
                }
                let children = IUIAutomationElementArray::from_raw(raw);
                let n = children.Length().map_err(|_| Issue::NoFrame)?;
                if n < 0 || count + stack.len() + n as usize > MAX_NODES {
                    return Err(Issue::NoFrame);
                }
                for i in 0..n {
                    stack.push((children.GetElement(i).map_err(|_| Issue::NoFrame)?, depth + 1));
                }
            }
        }
        if !children_to_check.is_empty() {
            return Err(Issue::NoFrame);
        }
        Ok(())
    }
    pub fn controls(&mut self, t: &Target) -> Result<Vec<Control>, Issue> {
        self.store.clear();
        let h = probe::hwnd(t.window);
        if probe::pid_of(h) != t.pid || probe::start_time(t.pid) != Some(t.created) {
            return Err(Issue::Stale);
        }
        // SAFETY: COM objects stay on this MTA thread, never sent to the UI.
        unsafe {
            let root = self
                .uia
                .ElementFromHandleBuildCache(h, &self.cache)
                .map_err(|_| Issue::Unavailable)?;
            if root.CurrentNativeWindowHandle().ok() != Some(h) || root.CachedProcessId().ok() != Some(t.pid as i32) {
                return Err(Issue::Stale);
            }
            let mut out = Vec::new();
            let mut stack = vec![(root, 0)];
            let mut count = 0;
            while let Some((node, depth)) = stack.pop() {
                count += 1;
                if count > MAX_NODES || depth > MAX_DEPTH {
                    return Err(Issue::Unavailable);
                }
                if node.CachedProcessId().ok() != Some(t.pid as i32) || Self::cached_password(&node) != Some(false) {
                    continue;
                }
                let ty = node.CachedControlType().map_err(|_| Issue::Unavailable)?;
                if depth > 0 && ty == UIA_WindowControlTypeId {
                    continue;
                }
                if depth > 0
                    && [
                        UIA_ButtonControlTypeId,
                        UIA_HyperlinkControlTypeId,
                        UIA_EditControlTypeId,
                        UIA_TabItemControlTypeId,
                        UIA_CheckBoxControlTypeId,
                    ]
                    .contains(&ty)
                    && desktop::eligible(
                        Some(false),
                        node.CachedIsEnabled().is_ok_and(|v| v.as_bool()),
                        node.CachedIsOffscreen().map(|b| b.as_bool()).unwrap_or(true),
                        true,
                    )
                {
                    let name = node.CachedName().map_err(|_| Issue::Unavailable)?.to_string();
                    let id = node.CachedAutomationId().map_err(|_| Issue::Unavailable)?.to_string();
                    let r = node.CachedBoundingRectangle().map_err(|_| Issue::Unavailable)?;
                    if ty == UIA_EditControlTypeId && protected_field(&name, &id) {
                        continue;
                    }
                    if desktop::clean(&name)
                        && name.chars().count() <= 150
                        && (ty == UIA_EditControlTypeId || !name.trim().is_empty())
                        && r.right > r.left
                        && r.bottom > r.top
                    {
                        out.push(Control {
                            kind: if ty == UIA_EditControlTypeId {
                                Kind::Field
                            } else if ty == UIA_TabItemControlTypeId {
                                Kind::Tab
                            } else if ty == UIA_CheckBoxControlTypeId {
                                Kind::Checkbox
                            } else {
                                Kind::Button
                            },
                            name,
                            id,
                            bounds: [r.left, r.top, r.right, r.bottom],
                        });
                        self.store.push(node.clone());
                    }
                }
                if let Ok(children) = node.GetCachedChildren() {
                    let n = children.Length().map_err(|_| Issue::Unavailable)?;
                    if n < 0 || count + stack.len() + n as usize > MAX_NODES {
                        return Err(Issue::Unavailable);
                    }
                    for i in (0..n).rev() {
                        stack.push((children.GetElement(i).map_err(|_| Issue::Unavailable)?, depth + 1));
                    }
                }
            }
            Ok(out)
        }
    }

    pub fn live(
        &self,
        index: usize,
        t: &Target,
        control: &Control,
        prior: Option<&IUIAutomationElement>,
    ) -> Result<IUIAutomationElement, Issue> {
        let node = self.store.get(index).ok_or(Issue::Stale)?;
        // SAFETY: only in-apartment references for the re-resolved selection.
        unsafe {
            if let Some(prev) = prior
                && !self.uia.CompareElements(prev, node).is_ok_and(|v| v.as_bool())
            {
                return Err(Issue::Stale);
            }
            if !desktop::eligible(
                Self::current_password(node),
                node.CurrentIsEnabled().is_ok_and(|v| v.as_bool()),
                node.CurrentIsOffscreen().map(|b| b.as_bool()).unwrap_or(true),
                node.CurrentProcessId().ok() == Some(t.pid as i32),
            ) {
                return Err(Issue::Stale);
            }
            let ty = match control.kind {
                Kind::Button if node.CachedControlType().ok() == Some(UIA_HyperlinkControlTypeId) => {
                    UIA_HyperlinkControlTypeId
                }
                Kind::Button => UIA_ButtonControlTypeId,
                Kind::Field => UIA_EditControlTypeId,
                Kind::Tab => UIA_TabItemControlTypeId,
                Kind::Checkbox => UIA_CheckBoxControlTypeId,
            };
            let r = node.CurrentBoundingRectangle().map_err(|_| Issue::Stale)?;
            if (control.kind == Kind::Field && protected_field(&control.name, &control.id))
                || node.CurrentControlType().ok() != Some(ty)
                || node.CurrentName().map_err(|_| Issue::Stale)? != control.name
                || node.CurrentAutomationId().map_err(|_| Issue::Stale)? != control.id
                || [r.left, r.top, r.right, r.bottom] != control.bounds
            {
                return Err(Issue::Stale);
            }
        }
        Ok(node.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::Win32::System::WinRT::{RO_INIT_MULTITHREADED, RoInitialize, RoUninitialize};
    use windows::Win32::UI::WindowsAndMessaging::{
        CreateWindowExW, DestroyWindow, DispatchMessageW, ES_PASSWORD, MSG, PM_REMOVE, PeekMessageW, WINDOW_STYLE,
        WS_CHILD, WS_POPUP, WS_VISIBLE,
    };
    use windows::core::w;

    // Synthetic hidden parent and its empty edit only. Never capture, type
    // into a field, read field values, inspect other apps or draw anything.
    fn hidden_check(root_password: bool, child_password: bool) -> Result<(), Issue> {
        // SAFETY: the hidden parent owns the test edit and lives until the worker has returned.
        unsafe {
            let style = |password| WINDOW_STYLE(if password { ES_PASSWORD as u32 } else { 0 });
            let h = CreateWindowExW(
                Default::default(),
                w!("EDIT"),
                w!(""),
                WS_POPUP | style(root_password),
                0,
                0,
                320,
                120,
                None,
                None,
                None,
                None,
            )
            .unwrap();
            let _edit = CreateWindowExW(
                Default::default(),
                w!("EDIT"),
                w!(""),
                WS_CHILD | WS_VISIBLE | style(child_password),
                5,
                5,
                140,
                32,
                Some(h),
                None,
                None,
                None,
            )
            .unwrap();
            let pid = std::process::id();
            let t = Target {
                window: h.0 as isize,
                pid,
                created: probe::start_time(pid).unwrap(),
                title: "Example".into(),
                image: "example.exe".into(),
            };
            let worker = std::thread::spawn(move || {
                RoInitialize(RO_INIT_MULTITHREADED).unwrap();
                let result = WinAx::single().and_then(|ax| ax.picture_safe(&t));
                RoUninitialize();
                result
            });
            let mut msg = MSG::default();
            let started = std::time::Instant::now();
            while !worker.is_finished() {
                assert!(started.elapsed() < std::time::Duration::from_secs(10));
                while PeekMessageW(&mut msg, Some(h), 0, 0, PM_REMOVE).as_bool() {
                    DispatchMessageW(&msg);
                }
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
            DestroyWindow(h).unwrap();
            worker.join().unwrap()
        }
    }

    #[test]
    fn hidden_ocr_password_policy() {
        assert_eq!(hidden_check(false, false), Ok(()));
        assert_eq!(hidden_check(true, false), Err(Issue::NoFrame));
        assert_eq!(hidden_check(false, true), Err(Issue::NoFrame));
    }

    #[test]
    fn unsupported_and_synthesized_password_values_are_not_false() {
        assert_eq!(explicit_password(&false.into()), Some(false));
        assert_eq!(explicit_password(&true.into()), Some(true));
        assert_eq!(explicit_password(&0_i32.into()), None);
        assert_eq!(explicit_password(&VARIANT::default()), None);
    }

    #[test]
    fn only_known_explicitly_non_password_controls_pass() {
        let edit = UIA_EditControlTypeId.0;
        assert!(plain_node(edit, &false.into()));
        assert!(!plain_node(edit, &true.into()));
        assert!(!plain_node(edit, &VARIANT::default()));
        assert!(!plain_node(edit, &0_i32.into()));
        assert!(!plain_node(0, &false.into()));
        assert!(!plain_node(UIA_CustomControlTypeId.0, &false.into()));
    }
}
