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

/// Types a live transcript as it settles. The service resends the whole phrase so far and may still
/// revise it, so a word goes out only once it is not the last word and has come back unchanged in two
/// updates in a row. Work is done in whole words, never characters, so a revised word can never leave
/// half a word behind. Words that could still become a voice command ("new" before "line") wait.
#[derive(Default)]
pub struct LiveTyper {
    sent: Vec<String>,
    prev: Vec<String>,
    /// A text field has focus, so screenshot and recording words are plain text and never wait.
    pub field_focused: bool,
}

fn norm(w: &str) -> String {
    w.chars().filter(|c| c.is_alphanumeric()).flat_map(char::to_lowercase).collect()
}

impl LiveTyper {
    pub fn is_empty(&self) -> bool {
        self.sent.is_empty()
    }

    /// Where the untyped words start in `words`. Usually right after the last typed word, found near
    /// where it should be. If the service has since merged or split a word ("say see" became "Saysy"),
    /// it is the point whose letters so far best match the letters already typed.
    fn start(&self, words: &[&str]) -> usize {
        let n = self.sent.len();
        let Some(last) = self.sent.last().map(|w| norm(w)) else { return 0 };
        for j in [n - 1, n.saturating_sub(2), n, n.saturating_sub(3), n + 1] {
            if j < words.len() && norm(words[j]) == last {
                return j + 1;
            }
        }
        let typed: usize = self.sent.iter().map(|w| norm(w).len()).sum();
        let (mut best, mut best_gap, mut len) = (0, typed, 0usize);
        for (i, w) in words.iter().enumerate() {
            len += norm(w).len();
            let gap = len.abs_diff(typed);
            if gap < best_gap {
                (best, best_gap) = (i + 1, gap);
            }
        }
        best
    }

    /// The newly settled words of a live update, ready to type, or None.
    pub fn next(&mut self, partial: &str) -> Option<String> {
        let words: Vec<&str> = partial.split_whitespace().collect();
        let prev = std::mem::replace(&mut self.prev, words.iter().map(|w| w.to_string()).collect());
        if crate::commands::could_be_command(partial, self.field_focused) {
            return None;
        }
        // Settled: every word but the last, as far as the previous update agrees word for word.
        let mut settled = 0;
        while settled + 1 < words.len() && prev.get(settled).map(String::as_str) == Some(words[settled]) {
            settled += 1;
        }
        let from = self.start(&words);
        if settled <= from {
            return None;
        }
        let new = &words[from..settled];
        let piece = if self.sent.is_empty() { new.join(" ") } else { format!(" {}", new.join(" ")) };
        self.sent.extend(new.iter().map(|w| w.to_string()));
        Some(piece)
    }

    /// What is left to type once the final text is in, ending with a space. None when nothing was
    /// typed live, so the caller handles the whole phrase (and voice commands) itself.
    pub fn finish(&mut self, final_text: &str) -> Option<String> {
        if self.sent.is_empty() {
            return None;
        }
        let words: Vec<&str> = final_text.split_whitespace().collect();
        let from = self.start(&words).min(words.len());
        let rest = words[from..].join(" ");
        self.sent.clear();
        self.prev.clear();
        Some(if rest.is_empty() { " ".into() } else { format!(" {rest} ") })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Feeds updates the way the service sends them and returns everything typed.
    fn run(updates: &[&str], fin: &str) -> String {
        let mut t = LiveTyper::default();
        let mut out = String::new();
        for u in updates {
            if let Some(p) = t.next(u) {
                out.push_str(&p);
            }
        }
        out.push_str(&t.finish(fin).unwrap_or_default());
        out
    }

    #[test]
    fn types_settled_words_and_the_rest_at_the_end() {
        let out = run(
            &["hello there", "hello there how are", "hello there how are you", "hello there how are you doing today"],
            "Hello there, how are you doing today?",
        );
        assert_eq!(out, "hello there how are you doing today? ");
    }

    #[test]
    fn revised_words_never_leave_fragments() {
        // The service first hears "with" and later changes it to "within" and adds words.
        let out = run(
            &["I connected with", "I connected with Claude", "I connected within Claude and", "I connected within Claude and it typed"],
            "I connected with Claude and it typed.",
        );
        assert!(!out.contains("withth") && !out.contains("hin"), "{out}");
        assert!(out.ends_with("it typed. "), "{out}");
        assert_eq!(out.split_whitespace().count(), 7, "{out}");
    }

    #[test]
    fn merged_word_does_not_repeat() {
        // "say see" becomes "Saysy" after it was typed.
        let out = run(
            &["I am using say see", "I am using say see and it", "I am using Saysy and it works", "I am using Saysy and it works well"],
            "I am using Saysy and it works well.",
        );
        assert_eq!(out.matches("and").count(), 1, "{out}");
        assert!(out.ends_with("works well. "), "{out}");
    }

    #[test]
    fn first_words_go_out_without_waiting_for_three() {
        let mut t = LiveTyper::default();
        assert_eq!(t.next("I think"), None);
        assert_eq!(t.next("I think").as_deref(), Some("I"));
    }

    #[test]
    fn short_commands_are_not_typed_live() {
        let mut t = LiveTyper::default();
        assert_eq!(t.next("new line"), None);
        assert_eq!(t.next("new line"), None);
        assert_eq!(t.next("take a"), None);
        assert_eq!(t.next("take a"), None);
        let mut t = LiveTyper::default();
        assert_eq!(t.next("screenshot"), None);
        assert_eq!(t.next("screenshot"), None);
        assert_eq!(t.finish("Screenshot."), None);
    }

    #[test]
    fn focused_field_holds_only_a_lone_new_line() {
        // A lone "new line" is never typed, so the phrase goes to the command check and presses Enter.
        let mut t = LiveTyper { field_focused: true, ..Default::default() };
        assert_eq!(t.next("new line"), None);
        assert_eq!(t.next("new line"), None);
        assert_eq!(t.finish("New line."), None);
        // "take a screenshot of this" types as fast as any sentence: no hold in a text field.
        let mut t = LiveTyper { field_focused: true, ..Default::default() };
        assert_eq!(t.next("take a"), None);
        assert_eq!(t.next("take a screenshot"), Some("take a".into()));
        // "new" waits one update only until the next word shows it isn't "new line".
        let mut t = LiveTyper { field_focused: true, ..Default::default() };
        assert_eq!(t.next("new idea"), None);
        assert_eq!(t.next("new idea is"), Some("new idea".into()));
    }
}
