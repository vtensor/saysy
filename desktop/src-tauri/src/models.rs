//! Local speech models (Windows and Linux): GGUF files run by transcribe.cpp, the engine Handy uses.
//! Nothing downloads until the user picks a model and confirms.

use serde::Serialize;
use std::io::{Read, Write};
use std::path::PathBuf;

#[derive(Clone, Copy, Debug, Serialize)]
pub struct ModelInfo {
    pub id: &'static str,
    pub title: &'static str,
    pub note: &'static str,
    pub url: &'static str,
    pub file: &'static str,
    pub bytes: u64,
    pub multilingual: bool,
}

pub const MODELS: &[ModelInfo] = &[
    ModelInfo {
        id: "multilingual",
        title: "Multilingual (recommended)",
        note: "Whisper Large v3 Turbo. Hindi, English and 90+ languages.",
        url: "https://huggingface.co/handy-computer/whisper-large-v3-turbo-gguf/resolve/main/whisper-large-v3-turbo-Q5_K_M.gguf",
        file: "whisper-large-v3-turbo-Q5_K_M.gguf",
        bytes: 619_628_096,
        multilingual: true,
    },
    ModelInfo {
        id: "english",
        title: "High accuracy English",
        note: "Parakeet TDT 0.6B v3. English and European languages, no Hindi.",
        url: "https://huggingface.co/handy-computer/parakeet-tdt-0.6b-v3-gguf/resolve/main/parakeet-tdt-0.6b-v3-Q5_K_M.gguf",
        file: "parakeet-tdt-0.6b-v3-Q5_K_M.gguf",
        bytes: 548_946_272,
        multilingual: false,
    },
];

pub fn find(id: &str) -> &'static ModelInfo {
    MODELS.iter().find(|m| m.id == id).unwrap_or(&MODELS[0])
}

pub fn dir() -> PathBuf {
    let d = crate::settings::app_dir().join("models");
    let _ = std::fs::create_dir_all(&d);
    d
}

pub fn path(m: &ModelInfo) -> PathBuf {
    dir().join(m.file)
}

pub fn installed(m: &ModelInfo) -> bool {
    std::fs::metadata(path(m)).map(|md| md.len() == m.bytes).unwrap_or(false)
}

pub fn remove(m: &ModelInfo) -> anyhow::Result<()> {
    for p in [path(m), path(m).with_extension("gguf.part")] {
        if p.exists() {
            std::fs::remove_file(p)?;
        }
    }
    Ok(())
}

/// Downloads to a .part file and renames only when the size matches, so a failed download never
/// leaves a half-installed model. A later retry resumes from the partial file.
pub fn download(m: &ModelInfo, mut progress: impl FnMut(u64, u64), cancel: &std::sync::atomic::AtomicBool) -> anyhow::Result<()> {
    if installed(m) {
        progress(m.bytes, m.bytes);
        return Ok(());
    }
    let part = path(m).with_extension("gguf.part");
    let mut have = std::fs::metadata(&part).map(|md| md.len()).unwrap_or(0);
    if have > m.bytes {
        std::fs::remove_file(&part)?;
        have = 0;
    }
    let client = reqwest::blocking::Client::builder()
        .connect_timeout(std::time::Duration::from_secs(20))
        .timeout(None::<std::time::Duration>)
        .build()?;
    let mut req = client.get(m.url);
    if have > 0 {
        req = req.header("Range", format!("bytes={have}-"));
    }
    let mut resp = req.send().map_err(|e| anyhow::anyhow!("Download failed: {e}"))?;
    let status = resp.status();
    anyhow::ensure!(status.is_success(), "Download failed ({status})");
    if have > 0 && status.as_u16() != 206 {
        have = 0; // server ignored the range: start over
    }
    let mut f = std::fs::OpenOptions::new().create(true).write(true).append(have > 0).truncate(have == 0).open(&part)?;
    let mut buf = vec![0u8; 1 << 16];
    let mut got = have;
    let mut last = std::time::Instant::now();
    loop {
        if cancel.load(std::sync::atomic::Ordering::Relaxed) {
            anyhow::bail!("Download cancelled");
        }
        let n = resp.read(&mut buf).map_err(|e| anyhow::anyhow!("Download interrupted: {e}"))?;
        if n == 0 {
            break;
        }
        f.write_all(&buf[..n])?;
        got += n as u64;
        if last.elapsed().as_millis() > 200 {
            progress(got, m.bytes);
            last = std::time::Instant::now();
        }
    }
    f.flush()?;
    drop(f);
    anyhow::ensure!(got == m.bytes, "Download incomplete ({got} of {} bytes). Try again to resume.", m.bytes);
    std::fs::rename(&part, path(m))?;
    progress(m.bytes, m.bytes);
    Ok(())
}
