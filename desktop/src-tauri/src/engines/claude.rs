//! Claude Code's speech-to-text service (the one `/voice` uses), with the user's claude.ai login.
//! Protocol, verified on macOS: 16 kHz mono linear16 binary frames, JSON KeepAlive / CloseStream;
//! the server answers TranscriptText {data} + TranscriptEndpoint, then TranscriptStreamEnd after CloseStream.

use serde_json::Value;
use std::time::{Duration, Instant};
use tungstenite::client::IntoClientRequest;
use tungstenite::{Message, WebSocket};

pub fn credentials_path() -> std::path::PathBuf {
    let dir = std::env::var_os("CLAUDE_CONFIG_DIR")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| super::home().join(".claude"));
    dir.join(".credentials.json")
}

/// The OAuth access token Claude Code saved. On Windows and Linux it lives in ~/.claude/.credentials.json.
pub fn token() -> Option<String> {
    if let Ok(t) = std::env::var("CLAUDE_CODE_OAUTH_TOKEN") {
        if !t.is_empty() {
            return Some(t);
        }
    }
    let bytes = std::fs::read(credentials_path()).ok()?;
    let v: Value = serde_json::from_slice(&bytes).ok()?;
    v.get("claudeAiOauth")?.get("accessToken")?.as_str().filter(|s| !s.trim().is_empty()).map(|s| s.to_string())
}

pub fn token_expired() -> bool {
    let Some(bytes) = std::fs::read(credentials_path()).ok() else { return false };
    let Ok(v) = serde_json::from_slice::<Value>(&bytes) else { return false };
    let exp = v.get("claudeAiOauth").and_then(|o| o.get("expiresAt")).and_then(|e| e.as_f64());
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_millis() as f64;
    exp.map(|e| e < now).unwrap_or(false)
}

pub fn transcribe(pcm: &[f32], lang: &str) -> anyhow::Result<String> {
    let token = token().ok_or_else(|| anyhow::anyhow!("No Claude Code login found. Run `claude` and sign in."))?;
    let base = std::env::var("VOICE_STREAM_BASE_URL").unwrap_or_else(|_| "wss://api.anthropic.com".into());
    let url = format!(
        "{base}/api/ws/speech_to_text/voice_stream?encoding=linear16&sample_rate=16000&channels=1&endpointing_ms=300&utterance_end_ms=1000&language={}",
        if lang == "hi" { "hi" } else { "en" }
    );
    let mut req = url.into_client_request()?;
    let h = req.headers_mut();
    h.insert("Authorization", format!("Bearer {token}").parse()?);
    h.insert("x-app", "cli".parse()?);
    h.insert("User-Agent", "claude-cli/2.1.340 (external, cli)".parse()?);
    h.insert("anthropic-beta", "oauth-2025-04-20".parse()?);

    let (mut ws, _resp) = tungstenite::connect(req).map_err(|e| match &e {
        tungstenite::Error::Http(r) if r.status().as_u16() == 401 || r.status().as_u16() == 403 => {
            anyhow::anyhow!("Claude login was rejected. Open Claude Code once to refresh it.")
        }
        _ => anyhow::anyhow!("Couldn't reach the Claude speech service: {e}"),
    })?;
    set_timeout(&mut ws, Duration::from_secs(15));

    ws.send(Message::text(r#"{"type":"KeepAlive"}"#))?;
    // Send the utterance in 100 ms frames, then close the stream so the server finalizes it.
    let bytes = crate::audio::to_pcm16(pcm);
    for chunk in bytes.chunks(3200) {
        ws.send(Message::binary(chunk.to_vec()))?;
    }
    ws.send(Message::text(r#"{"type":"CloseStream"}"#))?;

    let mut done: Vec<String> = Vec::new();
    let mut current = String::new();
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        if Instant::now() > deadline {
            break;
        }
        let msg = match ws.read() {
            Ok(m) => m,
            Err(tungstenite::Error::ConnectionClosed) | Err(tungstenite::Error::AlreadyClosed) => break,
            Err(tungstenite::Error::Io(e)) if e.kind() == std::io::ErrorKind::WouldBlock || e.kind() == std::io::ErrorKind::TimedOut => break,
            Err(e) => {
                if done.is_empty() && current.is_empty() {
                    return Err(e.into());
                }
                break;
            }
        };
        let text = match msg {
            Message::Text(t) => t.to_string(),
            Message::Binary(b) => String::from_utf8_lossy(&b).to_string(),
            Message::Close(_) => break,
            _ => continue,
        };
        let Ok(v) = serde_json::from_str::<Value>(&text) else { continue };
        match v.get("type").and_then(|t| t.as_str()).unwrap_or("") {
            "TranscriptText" => current = v.get("data").and_then(|d| d.as_str()).unwrap_or("").to_string(),
            "TranscriptEndpoint" => {
                if !current.trim().is_empty() {
                    done.push(current.trim().to_string());
                }
                current.clear();
            }
            "TranscriptStreamEnd" => break,
            "TranscriptError" | "error" => {
                let m = v.get("description").or(v.get("message")).or(v.get("error_code")).and_then(|d| d.as_str()).unwrap_or("unknown");
                anyhow::bail!("Claude speech error: {m}");
            }
            _ => {}
        }
    }
    if !current.trim().is_empty() {
        done.push(current.trim().to_string());
    }
    let _ = ws.close(None);
    Ok(done.join(" "))
}

fn set_timeout(ws: &mut WebSocket<tungstenite::stream::MaybeTlsStream<std::net::TcpStream>>, t: Duration) {
    use tungstenite::stream::MaybeTlsStream;
    let tcp = match ws.get_mut() {
        MaybeTlsStream::Plain(s) => Some(&*s),
        MaybeTlsStream::Rustls(s) => Some(s.get_ref()),
        _ => None,
    };
    if let Some(s) = tcp {
        let _ = s.set_read_timeout(Some(t));
    }
}

/// What a live stream left behind: the final text, and all the audio it carried (for a fallback).
pub struct LiveResult {
    pub text: anyhow::Result<String>,
    pub audio: Vec<f32>,
}

/// Live mode, as Claude Code's own `/voice` uses it (`use_conversation_engine=true`). Audio flows in
/// from `rx` while the person talks; the server answers every 0.2 to 0.5 s with the whole utterance so
/// far (`TranscriptText`, cumulative, no final flag), which goes to `on_partial`. When `rx` closes, the
/// stream is closed and the final text returned.
pub fn stream(rx: std::sync::mpsc::Receiver<Vec<f32>>, lang: &str, mut on_partial: impl FnMut(&str)) -> LiveResult {
    let mut audio: Vec<f32> = Vec::new();
    let text = stream_inner(&rx, lang, &mut on_partial, &mut audio);
    // Keep the rest of the audio, so a fallback engine hears all of it.
    while let Ok(chunk) = rx.recv() {
        audio.extend_from_slice(&chunk);
    }
    LiveResult { text, audio }
}

fn stream_inner(
    rx: &std::sync::mpsc::Receiver<Vec<f32>>,
    lang: &str,
    on_partial: &mut impl FnMut(&str),
    audio: &mut Vec<f32>,
) -> anyhow::Result<String> {
    use std::sync::mpsc::TryRecvError;
    let token = token().ok_or_else(|| anyhow::anyhow!("No Claude Code login found. Run `claude` and sign in."))?;
    let base = std::env::var("VOICE_STREAM_BASE_URL").unwrap_or_else(|_| "wss://api.anthropic.com".into());
    let url = format!(
        "{base}/api/ws/speech_to_text/voice_stream?encoding=linear16&sample_rate=16000&channels=1&endpointing_ms=300&utterance_end_ms=1000&language={}&use_conversation_engine=true",
        if lang == "hi" { "hi" } else { "en" }
    );
    let mut req = url.into_client_request()?;
    let h = req.headers_mut();
    h.insert("Authorization", format!("Bearer {token}").parse()?);
    h.insert("x-app", "cli".parse()?);
    h.insert("User-Agent", "claude-cli/2.1.347 (external, cli)".parse()?);
    h.insert("anthropic-beta", "oauth-2025-04-20".parse()?);
    let (mut ws, _resp) = tungstenite::connect(req).map_err(|e| match &e {
        tungstenite::Error::Http(r) if r.status().as_u16() == 401 || r.status().as_u16() == 403 => {
            anyhow::anyhow!("Claude login was rejected. Open Claude Code once to refresh it.")
        }
        _ => anyhow::anyhow!("Couldn't reach the Claude speech service: {e}"),
    })?;
    // Short reads, so sending audio and reading text take turns on one thread.
    set_timeout(&mut ws, Duration::from_millis(20));
    ws.send(Message::text(r#"{"type":"KeepAlive"}"#))?;
    let mut last_keepalive = Instant::now();
    let mut latest = String::new();
    let mut closed_at: Option<Instant> = None;
    let mut pending: Vec<u8> = Vec::new();
    loop {
        // 1. Send whatever audio has arrived, in 100 ms frames.
        if closed_at.is_none() {
            loop {
                match rx.try_recv() {
                    Ok(chunk) => {
                        audio.extend_from_slice(&chunk);
                        pending.extend_from_slice(&crate::audio::to_pcm16(&chunk));
                    }
                    Err(TryRecvError::Empty) => break,
                    Err(TryRecvError::Disconnected) => {
                        closed_at = Some(Instant::now());
                        break;
                    }
                }
            }
            while pending.len() >= 3200 || (closed_at.is_some() && !pending.is_empty()) {
                let n = pending.len().min(3200);
                let frame: Vec<u8> = pending.drain(..n).collect();
                ws.send(Message::binary(frame))?;
            }
            if closed_at.is_some() {
                ws.send(Message::text(r#"{"type":"CloseStream"}"#))?;
            } else if last_keepalive.elapsed() > Duration::from_secs(8) {
                ws.send(Message::text(r#"{"type":"KeepAlive"}"#))?;
                last_keepalive = Instant::now();
            }
        }
        if let Some(t) = closed_at {
            if t.elapsed() > Duration::from_secs(5) {
                break; // The server never finished; use what it sent.
            }
        }
        // 2. Read what the server has said.
        let msg = match ws.read() {
            Ok(m) => m,
            Err(tungstenite::Error::Io(e)) if e.kind() == std::io::ErrorKind::WouldBlock || e.kind() == std::io::ErrorKind::TimedOut => continue,
            Err(tungstenite::Error::ConnectionClosed) | Err(tungstenite::Error::AlreadyClosed) => break,
            Err(e) => {
                if latest.is_empty() {
                    return Err(e.into());
                }
                break;
            }
        };
        let text = match msg {
            Message::Text(t) => t.to_string(),
            Message::Binary(b) => String::from_utf8_lossy(&b).to_string(),
            Message::Close(_) => break,
            _ => continue,
        };
        let Ok(v) = serde_json::from_str::<Value>(&text) else { continue };
        match v.get("type").and_then(|t| t.as_str()).unwrap_or("") {
            "TranscriptText" => {
                latest = v.get("data").and_then(|d| d.as_str()).unwrap_or("").to_string();
                if closed_at.is_none() {
                    on_partial(&latest);
                }
            }
            "TranscriptStreamEnd" => break,
            "TranscriptError" | "error" => {
                let m = v.get("description").or(v.get("message")).or(v.get("error_code")).and_then(|d| d.as_str()).unwrap_or("unknown");
                anyhow::bail!("Claude speech error: {m}");
            }
            _ => {}
        }
    }
    let _ = ws.close(None);
    Ok(latest.trim().to_string())
}

/// Decides what to type from a cumulative partial: hold back the last word (it may still grow or take
/// a comma), wait for 5 words (so a lone command like "screenshot" is never typed), and only extend.
/// Returns the new piece to type, if any, and updates `sent`.
pub fn next_piece(partial: &str, sent: &mut String) -> Option<String> {
    if partial.split_whitespace().count() < 5 {
        return None;
    }
    let cut = partial.trim_end().rfind(char::is_whitespace)?;
    let stable = partial[..cut].trim_start();
    if stable.len() <= sent.len() || !stable.starts_with(sent.as_str()) {
        return None; // Nothing new, or the server revised earlier words: keep what's typed.
    }
    let mut piece = stable[sent.len()..].to_string();
    if sent.is_empty() {
        piece = piece.trim_start().to_string();
    }
    *sent = stable.to_string();
    Some(piece)
}

/// The rest to type once the final text is in.
pub fn final_piece(final_text: &str, sent: &str) -> Option<String> {
    let f = final_text.trim();
    if sent.is_empty() {
        return None; // Nothing typed yet: the caller handles it as a whole sentence (commands too).
    }
    if f.starts_with(sent) {
        Some(f[sent.len()..].to_string())
    } else {
        Some(String::new()) // Revised: keep what's typed, never type it twice.
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pieces_extend_and_hold_last_word() {
        let mut sent = String::new();
        assert_eq!(next_piece("hello there how are", &mut sent), None);
        assert_eq!(next_piece("hello there how are you doing", &mut sent).as_deref(), Some("hello there how are you"));
        assert_eq!(next_piece("hello there how are you doing today, friend", &mut sent).as_deref(), Some(" doing today,"));
        assert_eq!(next_piece("hello there how are you doing today, friend", &mut sent), None);
        assert_eq!(final_piece("hello there how are you doing today, friend.", &sent).as_deref(), Some(" friend."));
        assert_eq!(final_piece("screenshot", ""), None);
    }
}
