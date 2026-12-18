//! Narrow view for the writer. Reuse WinAx's COM session and cache, but
//! bind exactly one HWND. Never collect the values of surrounding fields.
use super::*;
use crate::desktop::{self, Control, Issue, Kind, Target};
use windows::Win32::UI::Accessibility::{
    UIA_ButtonControlTypeId, UIA_CheckBoxControlTypeId, UIA_EditControlTypeId, UIA_IsOffscreenPropertyId,
    UIA_TabItemControlTypeId, UIA_WindowControlTypeId,
};
impl WinAx {
    pub fn single() -> Result<Self, Issue> {
        let session = Self::new().map_err(|_| Issue::Unavailable)?;
        unsafe { session.cache.AddProperty(UIA_IsOffscreenPropertyId) }.map_err(|_| Issue::Unavailable)?;
        Ok(session)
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
                if node.CachedProcessId().ok() != Some(t.pid as i32)
                    || node.CachedIsPassword().map(|b| b.as_bool()).unwrap_or(true)
                {
                    continue;
                }
                let ty = node.CachedControlType().map_err(|_| Issue::Unavailable)?;
                if depth > 0 && ty == UIA_WindowControlTypeId {
                    continue;
                }
                if depth > 0
                    && [
                        UIA_ButtonControlTypeId,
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
                node.CurrentIsPassword().ok().map(|v| v.as_bool()),
                node.CurrentIsEnabled().is_ok_and(|v| v.as_bool()),
                node.CurrentIsOffscreen().map(|b| b.as_bool()).unwrap_or(true),
                node.CurrentProcessId().ok() == Some(t.pid as i32),
            ) {
                return Err(Issue::Stale);
            }
            let ty = match control.kind {
                Kind::Button => UIA_ButtonControlTypeId,
                Kind::Field => UIA_EditControlTypeId,
                Kind::Tab => UIA_TabItemControlTypeId,
                Kind::Checkbox => UIA_CheckBoxControlTypeId,
            };
            let r = node.CurrentBoundingRectangle().map_err(|_| Issue::Stale)?;
            if node.CurrentControlType().ok() != Some(ty)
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
