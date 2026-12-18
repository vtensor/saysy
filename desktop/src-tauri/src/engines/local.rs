//! Local engine: transcribe.cpp (ggml) with the downloaded GGUF model. Uses the GPU through Vulkan
//! when the build has it and a GPU is present; otherwise the CPU.

use std::cell::RefCell;
use transcribe_cpp::{Model, RunOptions};

struct Loaded {
    id: String,
    session: transcribe_cpp::Session,
}

thread_local! {
    // Transcription runs on one worker thread, so the loaded model lives there.
    static LOADED: RefCell<Option<Loaded>> = const { RefCell::new(None) };
}

pub fn unload() {
    LOADED.with(|l| *l.borrow_mut() = None);
}

pub fn transcribe(pcm: &[f32], lang: &str, model_id: &str) -> anyhow::Result<String> {
    let info = crate::models::find(model_id);
    anyhow::ensure!(crate::models::installed(info), "The local model isn't downloaded yet. Open Settings to download it.");
    LOADED.with(|cell| -> anyhow::Result<String> {
        let mut slot = cell.borrow_mut();
        if slot.as_ref().map(|l| l.id != info.id).unwrap_or(true) {
            *slot = None; // free the old model first
            let model = Model::load(crate::models::path(info)).map_err(|e| anyhow::anyhow!("Couldn't load the local model: {e}"))?;
            let session = model.session().map_err(|e| anyhow::anyhow!("Couldn't start the local model: {e}"))?;
            *slot = Some(Loaded { id: info.id.to_string(), session });
        }
        let loaded = slot.as_mut().unwrap();
        let opts = RunOptions {
            language: if info.multilingual { Some(if lang == "hi" { "hi".into() } else { "en".into() }) } else { None },
            ..Default::default()
        };
        let r = loaded.session.run(pcm, &opts).map_err(|e| anyhow::anyhow!("Local transcription failed: {e}"))?;
        Ok(r.text.trim().to_string())
    })
}
