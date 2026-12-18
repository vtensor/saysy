//! The Codex app's transcribe endpoint, with the user's ChatGPT login from ~/.codex/auth.json.

use base64::Engine as _;
use serde_json::Value;

pub fn auth_path() -> std::path::PathBuf {
    std::env::var_os("CODEX_HOME")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| super::home().join(".codex"))
        .join("auth.json")
}

pub fn auth() -> Option<(String, Option<String>)> {
    let bytes = std::fs::read(auth_path()).ok()?;
    let v: Value = serde_json::from_slice(&bytes).ok()?;
    let t = v.get("tokens")?;
    let token = t.get("access_token")?.as_str().filter(|s| !s.trim().is_empty())?.to_string();
    let account = t
        .get("account_id")
        .and_then(|a| a.as_str())
        .map(|s| s.to_string())
        .or_else(|| account_from_jwt(&token));
    Some((token, account))
}

fn account_from_jwt(token: &str) -> Option<String> {
    let payload = token.split('.').nth(1)?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(payload.trim_end_matches('=')).ok()?;
    let v: Value = serde_json::from_slice(&bytes).ok()?;
    v.get("https://api.openai.com/auth")?.get("chatgpt_account_id")?.as_str().map(|s| s.to_string())
}

pub fn transcribe(pcm: &[f32], lang: &str) -> anyhow::Result<String> {
    let (token, account) = auth().ok_or_else(|| anyhow::anyhow!("No Codex login found. Run `codex login`."))?;
    let wav = crate::audio::to_wav(pcm);
    let part = reqwest::blocking::multipart::Part::bytes(wav).file_name("audio.wav").mime_str("audio/wav")?;
    let form = reqwest::blocking::multipart::Form::new().part("file", part).text("language", if lang == "hi" { "hi" } else { "en" });
    let os = if cfg!(windows) { "windows" } else { "linux" };
    let mut req = reqwest::blocking::Client::builder()
        .timeout(std::time::Duration::from_secs(30))
        .build()?
        .post("https://chatgpt.com/backend-api/transcribe")
        .bearer_auth(token)
        .header("originator", "Codex Desktop")
        .header("User-Agent", format!("Codex Desktop/26.1 ({os}; {})", std::env::consts::ARCH))
        .multipart(form);
    if let Some(a) = account {
        req = req.header("ChatGPT-Account-Id", a);
    }
    let resp = req.send().map_err(|e| anyhow::anyhow!("Couldn't reach Codex: {e}"))?;
    let status = resp.status();
    let body = resp.text().unwrap_or_default();
    if status.as_u16() == 401 || status.as_u16() == 403 {
        anyhow::bail!("Codex login rejected. Open Codex once to refresh it.");
    }
    anyhow::ensure!(status.is_success(), "Codex transcription failed ({status})");
    let v: Value = serde_json::from_str(&body)?;
    Ok(v.get("text").and_then(|t| t.as_str()).unwrap_or("").trim().to_string())
}
