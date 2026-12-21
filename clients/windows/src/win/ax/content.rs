//! Explicit read mode only. Keep window text out of the normal observation.
use super::*;
use crate::desktop::{
    Issue, Target,
    content::{MAX_ROW, MAX_ROWS, MAX_TOTAL, Row, permitted},
};
use windows::Win32::UI::Accessibility::{
    IUIAutomationTextPattern, UIA_DocumentControlTypeId, UIA_EditControlTypeId, UIA_TextControlTypeId,
    UIA_TextPatternId, UIA_WindowControlTypeId,
};

fn visible_text(node: &IUIAutomationElement) -> Option<String> {
    // TextPattern limits a document to the ranges the provider reports
    // as visible. Never request DocumentRange or the clipboard.
    unsafe {
        let pattern = node
            .GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId)
            .ok()?;
        let ranges = pattern.GetVisibleRanges().ok()?;
        let n = ranges.Length().ok()?;
        if !(1..=8).contains(&n) {
            return None;
        }
        let mut lines = Vec::new();
        for i in 0..n {
            let part = ranges.GetElement(i).ok()?.GetText((MAX_ROW + 1) as i32).ok()?;
            if part.len() > MAX_ROW {
                return None;
            }
            lines.push(String::from_utf16(&part).ok()?);
        }
        Some(lines.join("\n"))
    }
}

impl WinAx {
    pub fn contents(&self, t: &Target) -> Result<Vec<Row>, Issue> {
        self.read_contents(t, false)
    }

    pub(super) fn citation_text(&self, t: &Target) -> Result<String, Issue> {
        let rows = self.read_contents(t, true)?;
        Ok(rows.into_iter().map(|row| row.text).collect::<Vec<_>>().join(" "))
    }

    fn read_contents(&self, t: &Target, citation: bool) -> Result<Vec<Row>, Issue> {
        let h = probe::hwnd(t.window);
        let same = || probe::pid_of(h) == t.pid && probe::start_time(t.pid) == Some(t.created);
        if !same() {
            return Err(Issue::Stale);
        }
        // SAFETY: scoped MTA, fresh window-bound cache. Reject foreign,
        // password and unknown subtrees before walking their children.
        unsafe {
            let root = self
                .uia
                .ElementFromHandleBuildCache(h, &self.cache)
                .map_err(|_| Issue::Unavailable)?;
            if root.CurrentNativeWindowHandle().ok() != Some(h) {
                return Err(Issue::Stale);
            }
            let mut stack = vec![(root, 0, false)];
            let mut documents = 0;
            let mut count = 0;
            let mut total = 0;
            let mut rows = Vec::new();
            while let Some((node, depth, in_document)) = stack.pop() {
                count += 1;
                if count > MAX_NODES || depth > MAX_DEPTH {
                    return Err(Issue::Unavailable);
                }
                if !permitted(t.pid, node.CachedProcessId().ok(), Self::cached_password(&node)) {
                    continue;
                }
                let ty = node.CachedControlType().map_err(|_| Issue::Unavailable)?;
                if depth > 0 && ty == UIA_WindowControlTypeId {
                    continue;
                }
                let plain = || permitted(t.pid, node.CurrentProcessId().ok(), Self::current_password(&node));
                if !plain() {
                    continue;
                }
                if citation && ty == UIA_EditControlTypeId {
                    continue;
                }
                if citation && ty == UIA_DocumentControlTypeId {
                    if in_document || !node.CurrentIsOffscreen().is_ok_and(|off| !off.as_bool()) {
                        continue;
                    }
                    documents += 1;
                    if documents != 1 {
                        return Err(Issue::SourceChanged);
                    }
                }
                let document = in_document || ty == UIA_DocumentControlTypeId;
                if (!citation || document)
                    && [UIA_TextControlTypeId, UIA_EditControlTypeId, UIA_DocumentControlTypeId].contains(&ty)
                    && node.CurrentIsOffscreen().is_ok_and(|v| !v.as_bool())
                    && node
                        .CurrentBoundingRectangle()
                        .is_ok_and(|r| r.right > r.left && r.bottom > r.top)
                    && node.CurrentControlType().ok() == Some(ty)
                {
                    let id = node.CurrentAutomationId().map_err(|_| Issue::Unavailable)?.to_string();
                    let (kind, value) = if ty == UIA_TextControlTypeId {
                        (
                            "text",
                            node.CurrentName().ok().and_then(|v| String::from_utf16(&v).ok()),
                        )
                    } else if ty == UIA_EditControlTypeId {
                        // Only visible edit controls, never a password value.
                        (
                            "field",
                            if plain() {
                                node.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
                                    .ok()
                                    .and_then(|p| p.CurrentValue().ok())
                                    .and_then(|v| String::from_utf16(&v).ok())
                            } else {
                                None
                            },
                        )
                    } else {
                        // Never aggregate embedded fields or nested password controls.
                        let leaf = node
                            .GetCachedChildren()
                            .map(|children| children.Length().ok() == Some(0))
                            .unwrap_or(false);
                        ("document", if leaf { visible_text(&node) } else { None })
                    };
                    if !plain() {
                        return Err(Issue::Stale);
                    }
                    if let Some(row) = value.and_then(|s| Row::new(kind, id, s)) {
                        total += row.text.encode_utf16().count();
                        if total > MAX_TOTAL || rows.len() >= MAX_ROWS {
                            return Err(Issue::Unavailable);
                        }
                        rows.push(row);
                        continue;
                    }
                    if ty == UIA_EditControlTypeId {
                        continue;
                    }
                }
                if let Ok(kids) = node.GetCachedChildren() {
                    let n = kids.Length().map_err(|_| Issue::Unavailable)?;
                    if n < 0 || count + stack.len() + n as usize > MAX_NODES {
                        return Err(Issue::Unavailable);
                    }
                    for i in (0..n).rev() {
                        stack.push((kids.GetElement(i).map_err(|_| Issue::Unavailable)?, depth + 1, document));
                    }
                }
            }
            if !same() {
                return Err(Issue::Stale);
            }
            Ok(rows)
        }
    }
}
