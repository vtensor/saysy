//! Putting results where the user is: typing into the focused field with keystrokes, the clipboard
//! only in Copy mode, screenshots and screen recordings.

use enigo::{Direction, Enigo, Key, Keyboard, Settings as EnigoSettings};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::time::Duration;

fn paste_keys() -> anyhow::Result<()> {
    let mut e = Enigo::new(&EnigoSettings::default()).map_err(|e| anyhow::anyhow!("{e}"))?;
    let modifier = if cfg!(target_os = "macos") { Key::Meta } else { Key::Control };
    e.key(modifier, Direction::Press).map_err(|e| anyhow::anyhow!("{e}"))?;
    let r = e.key(Key::Unicode('v'), Direction::Click);
    e.key(modifier, Direction::Release).map_err(|e| anyhow::anyhow!("{e}"))?;
    r.map_err(|e| anyhow::anyhow!("{e}"))
}

pub fn press_enter() -> anyhow::Result<()> {
    let mut e = Enigo::new(&EnigoSettings::default()).map_err(|e| anyhow::anyhow!("{e}"))?;
    e.key(Key::Return, Direction::Click).map_err(|e| anyhow::anyhow!("{e}"))
}

/// Types text into the focused field with direct keystrokes, so the clipboard is never touched.
/// Returns Ok(false) when typing isn't possible here (for example some Wayland desktops). The caller
/// then tells the user; it never falls back to the clipboard.
pub fn type_text(text: &str) -> anyhow::Result<bool> {
    let Ok(mut e) = Enigo::new(&EnigoSettings::default()) else { return Ok(false) };
    Ok(e.text(text).is_ok())
}

pub fn copy_text(text: &str) -> anyhow::Result<()> {
    arboard::Clipboard::new()
        .and_then(|mut c| c.set_text(text.to_string()))
        .map_err(|e| anyhow::anyhow!("Clipboard unavailable: {e}"))
}

/// Fallback mode: copy, then clear the clipboard after `secs` unless something else replaced it.
/// Windows and Linux give apps no reliable signal when a paste happens, so a timeout stands in for it.
pub fn copy_text_expiring(text: &str, secs: u64) -> anyhow::Result<()> {
    copy_text(text)?;
    let mine = text.to_string();
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_secs(secs));
        if let Ok(mut c) = arboard::Clipboard::new() {
            if c.get_text().map(|t| t == mine).unwrap_or(false) {
                let _ = c.clear();
            }
        }
    });
    Ok(())
}

/// Captures the monitor under the mouse and puts the image on the clipboard.
/// With `paste`, also pastes it into the focused field.
pub fn screenshot(paste: bool) -> anyhow::Result<()> {
    let (x, y) = Enigo::new(&EnigoSettings::default())
        .ok()
        .and_then(|e| enigo::Mouse::location(&e).ok())
        .unwrap_or((0, 0));
    let monitor = xcap::Monitor::from_point(x, y)
        .or_else(|_| xcap::Monitor::all().map_err(|e| e).and_then(|m| m.into_iter().next().ok_or(xcap::XCapError::new("no monitor"))))
        .map_err(|e| anyhow::anyhow!("No screen found: {e}"))?;
    let img = monitor.capture_image().map_err(|e| anyhow::anyhow!("Screenshot failed: {e}"))?;
    let (w, h) = (img.width() as usize, img.height() as usize);
    let data = arboard::ImageData { width: w, height: h, bytes: std::borrow::Cow::Owned(img.into_raw()) };
    arboard::Clipboard::new()
        .and_then(|mut c| c.set_image(data))
        .map_err(|e| anyhow::anyhow!("Clipboard unavailable: {e}"))?;
    if paste {
        std::thread::sleep(Duration::from_millis(60));
        let _ = paste_keys();
    }
    Ok(())
}

pub struct Recording {
    child: Child,
    pub path: PathBuf,
    pub started: std::time::Instant,
}

fn ffmpeg() -> Option<PathBuf> {
    // Prefer the copy the installer put next to our data, then PATH.
    let local = crate::settings::app_dir().join(if cfg!(windows) { "ffmpeg.exe" } else { "ffmpeg" });
    if local.exists() {
        return Some(local);
    }
    let name = if cfg!(windows) { "ffmpeg.exe" } else { "ffmpeg" };
    std::env::var_os("PATH").and_then(|p| std::env::split_paths(&p).map(|d| d.join(name)).find(|c| c.is_file()))
}

pub fn recordings_dir() -> PathBuf {
    let d = dirs::video_dir().unwrap_or_else(|| dirs::home_dir().unwrap_or_default().join("Videos")).join("Saysy");
    let _ = std::fs::create_dir_all(&d);
    d
}

/// Screen recording through ffmpeg: gdigrab on Windows, x11grab on Linux (X11).
pub fn start_recording() -> anyhow::Result<Recording> {
    let ff = ffmpeg().ok_or_else(|| anyhow::anyhow!("Screen recording needs ffmpeg. Install it, then try again."))?;
    let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_secs();
    let path = recordings_dir().join(format!("Recording {stamp}.mp4"));
    let mut cmd = Command::new(ff);
    cmd.arg("-y").arg("-loglevel").arg("error");
    if cfg!(windows) {
        cmd.args(["-f", "gdigrab", "-framerate", "30", "-i", "desktop"]);
    } else {
        anyhow::ensure!(
            std::env::var("WAYLAND_DISPLAY").is_err() || std::env::var("DISPLAY").is_ok(),
            "Screen recording on Wayland isn't supported yet."
        );
        let display = std::env::var("DISPLAY").unwrap_or_else(|_| ":0".into());
        cmd.args(["-f", "x11grab", "-framerate", "30", "-i", &display]);
    }
    cmd.args(["-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", "-movflags", "+faststart"]).arg(&path);
    cmd.stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }
    let child = cmd.spawn().map_err(|e| anyhow::anyhow!("Couldn't start ffmpeg: {e}"))?;
    Ok(Recording { child, path, started: std::time::Instant::now() })
}

pub fn stop_recording(mut r: Recording) -> anyhow::Result<PathBuf> {
    use std::io::Write;
    if let Some(stdin) = r.child.stdin.as_mut() {
        let _ = stdin.write_all(b"q");
        let _ = stdin.flush();
    }
    for _ in 0..100 {
        if r.child.try_wait()?.is_some() {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    if r.child.try_wait()?.is_none() {
        let _ = r.child.kill();
    }
    anyhow::ensure!(r.path.exists(), "The recording couldn't be saved.");
    // The path goes on the clipboard so it can be pasted; the folder opens so it can be dragged.
    let _ = copy_text(&r.path.to_string_lossy());
    Ok(r.path)
}
