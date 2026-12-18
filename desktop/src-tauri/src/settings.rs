use serde::{Deserialize, Serialize};
use std::path::PathBuf;

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    /// "claude" | "codex" | "local"
    pub engine: String,
    /// "en" | "hi"
    pub language: String,
    /// "multilingual" | "english"
    pub local_model: String,
    /// Type into the focused field (otherwise copy to the clipboard only).
    pub type_into_fields: bool,
    pub start_listening: bool,
    pub onboarded: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            engine: "claude".into(),
            language: "en".into(),
            local_model: "multilingual".into(),
            type_into_fields: true,
            start_listening: true,
            onboarded: false,
        }
    }
}

pub fn app_dir() -> PathBuf {
    let base = dirs::data_dir().unwrap_or_else(|| dirs::home_dir().unwrap_or_default().join(".local/share"));
    let d = base.join("Saysy");
    let _ = std::fs::create_dir_all(&d);
    d
}

fn path() -> PathBuf {
    app_dir().join("settings.json")
}

impl Settings {
    pub fn load() -> Self {
        std::fs::read(path())
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default()
    }

    pub fn save(&self) {
        if let Ok(b) = serde_json::to_vec_pretty(self) {
            let tmp = path().with_extension("json.tmp");
            if std::fs::write(&tmp, b).is_ok() {
                let _ = std::fs::rename(tmp, path());
            }
        }
    }

    /// Keep values inside the known set, so a hand-edited file can't break the app.
    pub fn sanitized(mut self) -> Self {
        if !["claude", "codex", "local"].contains(&self.engine.as_str()) {
            self.engine = "claude".into();
        }
        if !["en", "hi"].contains(&self.language.as_str()) {
            self.language = "en".into();
        }
        if !["multilingual", "english"].contains(&self.local_model.as_str()) {
            self.local_model = "multilingual".into();
        }
        self
    }
}
