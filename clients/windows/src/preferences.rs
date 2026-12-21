//! Only non-secret choices are serializable settings. Invalid files never
//! trigger a network connection, credential read or an arbitrary key binding.
use crate::service::Provider;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Shortcut {
    pub modifiers: u32,
    pub key: u32,
}

impl Default for Shortcut {
    fn default() -> Self {
        Self {
            modifiers: 3,
            key: u32::from(b'S'),
        }
    }
}
impl Shortcut {
    pub fn valid(self) -> bool {
        matches!(self.modifiers, 3 | 5 | 6 | 7) && matches!(self.key,48..=57|65..=90|112..=122)
    }
    pub fn display(self) -> String {
        let mut keys = Vec::new();
        if self.modifiers & 2 != 0 {
            keys.push("Ctrl".to_owned());
        }
        if self.modifiers & 1 != 0 {
            keys.push("Alt".to_owned());
        }
        if self.modifiers & 4 != 0 {
            keys.push("Shift".to_owned());
        }
        keys.push(if self.key >= 112 {
            format!("F{}", self.key - 111)
        } else {
            char::from_u32(self.key).unwrap_or('?').to_string()
        });
        keys.join(" + ")
    }
}

/// Reserve the replacement before releasing the current binding. If the new
/// combination is taken, both the UI and the old global shortcut remain valid.
#[derive(Default)]
pub struct Binding {
    current: Option<(i32, Shortcut)>,
}
impl Binding {
    pub fn current(&self) -> Option<(i32, Shortcut)> {
        self.current
    }
    pub fn change(
        &mut self,
        to: Option<Shortcut>,
        mut register: impl FnMut(i32, Shortcut) -> bool,
        mut unregister: impl FnMut(i32) -> bool,
    ) -> bool {
        if self.current.map(|(_, c)| c) == to {
            return true;
        }
        let new_id = if self.current.is_some_and(|(id, _)| id == 71) {
            72
        } else {
            71
        };
        if let Some(key) = to {
            if !key.valid() || !register(new_id, key) {
                return false;
            }
        }
        if let Some((id, _)) = self.current {
            if !unregister(id) {
                if to.is_some() {
                    unregister(new_id);
                }
                return false;
            }
        }
        self.current = to.map(|c| (new_id, c));
        true
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Preferences {
    pub provider: Provider,
    pub model: String,
    pub remember: bool,
    /// A user opt-out applies across providers. 'remember' alone only
    /// records whether a credential was successfully saved.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub session_only: bool,
    pub shortcut: Option<Shortcut>,
    #[serde(default = "voice_default")]
    pub voice: Option<Shortcut>,
    #[serde(default)]
    pub auto_actions_v1: bool,
    /// Full authority: never ask during a task. Only an explicit choice in
    /// the risk dialog turns it on; files without it load as off.
    #[serde(default)]
    pub full_authority_v1: bool,
}

fn voice_default() -> Option<Shortcut> {
    Some(Shortcut {
        modifiers: 3,
        key: u32::from(b'R'),
    })
}
impl Default for Preferences {
    fn default() -> Self {
        Self {
            provider: Provider::DeepSeek,
            model: Provider::DeepSeek.model().into(),
            remember: false,
            session_only: false,
            shortcut: Some(Shortcut::default()),
            voice: voice_default(),
            auto_actions_v1: false,
            full_authority_v1: false,
        }
    }
}
impl Preferences {
    pub fn path() -> Option<PathBuf> {
        let dir = PathBuf::from(std::env::var_os("LOCALAPPDATA")?);
        dir.is_absolute().then(|| dir.join("Skydiving").join("writer.json"))
    }
    fn valid(&self) -> bool {
        self.provider.valid_model(&self.model)
            && (!self.remember || (self.provider.cloud() && !self.session_only))
            && self.shortcut.is_none_or(Shortcut::valid)
            && self.voice.is_none_or(Shortcut::valid)
    }
    pub fn load(path: &Path) -> Option<Self> {
        if std::fs::metadata(path).ok()?.len() > 2048 {
            return None;
        }
        let prefs: Self = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
        let mut prefs = prefs;
        // A v12 user may already use the new default for show/hide.
        if prefs.shortcut == prefs.voice {
            prefs.voice = None;
        }
        prefs.valid().then_some(prefs)
    }
    pub fn save(&self, path: &Path) -> std::io::Result<()> {
        use std::io::{Error, Write};
        if !self.valid() {
            return Err(Error::other("invalid preferences"));
        }
        std::fs::create_dir_all(path.parent().ok_or_else(|| Error::other("missing directory"))?)?;
        let tmp = path.with_extension(format!("{}.tmp", std::process::id()));
        let mut f = std::fs::OpenOptions::new().create_new(true).write(true).open(&tmp)?;
        let result = (|| {
            f.write_all(&serde_json::to_vec(self)?)?;
            f.sync_all()?;
            drop(f);
            std::fs::rename(&tmp, path)
        })();
        if result.is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn replacement_rolls_back_if_taken_or_unregister_failed() {
        let mut b = Binding::default();
        let first = Shortcut::default();
        let second = Shortcut { modifiers: 6, key: 114 };
        assert_eq!(first.display(), "Ctrl + Alt + S");
        assert_eq!(second.display(), "Ctrl + Shift + F3");
        assert!(b.change(Some(first), |_, _| true, |_| panic!()));
        assert!(!b.change(Some(second), |_, _| false, |_| panic!()));
        assert_eq!(b.current(), Some((71, first)));
        let mut releases = Vec::new();
        assert!(!b.change(
            Some(second),
            |_, _| true,
            |id| {
                releases.push(id);
                id != 71
            }
        ));
        assert_eq!(releases, vec![71, 72]);
        assert_eq!(b.current(), Some((71, first)));
        assert!(b.change(Some(second), |_, _| true, |id| id == 71));
        assert!(b.change(None, |_, _| panic!(), |id| id == 72));
        assert!(b.current().is_none());
        for (modifiers, key) in [(0, 65), (2, 65), (8, 72), (6, 123), (3, 27), (1, 9), (7, 32)] {
            assert!(!Shortcut { modifiers, key }.valid());
        }
    }
    #[test]
    fn voice_binding_migrates_without_stealing_an_existing_shortcut() {
        let mut file = serde_json::to_value(Preferences::default()).unwrap();
        file.as_object_mut().unwrap().remove("voice");
        let path = std::env::temp_dir().join(format!(
            "writer-migrate-{}-{}.json",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::write(&path, file.to_string()).unwrap();
        assert_eq!(Preferences::load(&path).unwrap().voice, voice_default());
        file["shortcut"]["key"] = 82.into();
        std::fs::write(&path, file.to_string()).unwrap();
        let migrated = Preferences::load(&path).unwrap();
        assert!(migrated.voice.is_none());
        assert_eq!(migrated.shortcut, voice_default());
        std::fs::remove_file(path).unwrap();
    }
    #[test]
    fn settings_round_trip_without_credentials_or_content() {
        let dir = std::env::temp_dir().join(format!(
            "writer-prefs-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let path = dir.join("writer.json");
        let mut prefs = Preferences {
            remember: true,
            ..Default::default()
        };
        prefs.save(&path).unwrap();
        let mut raw: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(raw.as_object().unwrap().len(), 7);
        assert_eq!(raw["voice"]["key"], 82);
        assert_eq!(raw["auto_actions_v1"], false);
        assert_eq!(raw["full_authority_v1"], false);
        assert_eq!(Preferences::load(&path).unwrap(), prefs);
        let mut once = prefs.clone();
        once.session_only = true;
        assert!(once.save(&path).is_err());
        once.remember = false;
        once.save(&path).unwrap();
        assert_eq!(Preferences::load(&path).unwrap(), once);
        // Legacy files without auto_actions_v1 always default to false (never silently opt in).
        raw.as_object_mut().unwrap().remove("auto_actions_v1");
        raw.as_object_mut().unwrap().remove("full_authority_v1");
        std::fs::write(&path, raw.to_string()).unwrap();
        assert!(!Preferences::load(&path).unwrap().auto_actions_v1);
        assert!(!Preferences::load(&path).unwrap().full_authority_v1);
        // Legacy unknown confirmation keys are strictly rejected.
        raw["confirmRisky"] = false.into();
        std::fs::write(&path, raw.to_string()).unwrap();
        assert!(Preferences::load(&path).is_none());
        raw.as_object_mut().unwrap().remove("confirmRisky");
        prefs.auto_actions_v1 = true;
        prefs.shortcut = None;
        prefs.save(&path).unwrap();
        prefs.full_authority_v1 = true;
        prefs.save(&path).unwrap();
        let reloaded = Preferences::load(&path).unwrap();
        assert!(reloaded.auto_actions_v1 && reloaded.full_authority_v1);
        assert_eq!(reloaded.shortcut, None);
        raw["token"] = "synthetic".into();
        std::fs::write(&path, raw.to_string()).unwrap();
        assert!(Preferences::load(&path).is_none());
        prefs.model = "sk-fiction".into();
        assert!(prefs.save(&path).is_err());
        assert!(Preferences::load(&path).is_none());
        std::fs::remove_dir_all(dir).unwrap();
    }
}
