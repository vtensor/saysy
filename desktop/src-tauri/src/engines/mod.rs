pub mod claude;
pub mod codex;
#[cfg(feature = "local")]
pub mod local;

use std::path::PathBuf;

/// Where each engine gets its login, for the Settings "Connected" status.
pub fn home() -> PathBuf {
    dirs::home_dir().unwrap_or_default()
}

/// The engine that will really run: the chosen one, or the next signed-in one when its login is
/// missing (Claude, then Codex, then an installed local model). Returns (engine, fell_back).
pub fn effective(engine: &str, local_model: &str) -> (String, bool) {
    let ready = |e: &str| match e {
        "claude" => claude::token().is_some() && !claude::token_expired(),
        "codex" => codex::auth().is_some(),
        "local" => cfg!(feature = "local") && crate::models::installed(crate::models::find(local_model)),
        _ => false,
    };
    if ready(engine) {
        return (engine.to_string(), false);
    }
    for e in ["claude", "codex", "local"] {
        if e != engine && ready(e) {
            return (e.to_string(), true);
        }
    }
    (engine.to_string(), false) // nothing ready: let the chosen engine report its own error
}

pub fn transcribe(engine: &str, pcm: &[f32], lang: &str, local_model: &str) -> anyhow::Result<String> {
    match engine {
        "codex" => codex::transcribe(pcm, lang),
        "local" => {
            #[cfg(feature = "local")]
            {
                local::transcribe(pcm, lang, local_model)
            }
            #[cfg(not(feature = "local"))]
            {
                let _ = local_model;
                anyhow::bail!("This build has no local engine")
            }
        }
        _ => claude::transcribe(pcm, lang),
    }
}
