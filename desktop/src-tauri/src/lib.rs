pub mod audio;
pub mod commands;
pub mod engines;
pub mod focus;
pub mod models;
pub mod output;
pub mod settings;

use serde::Serialize;
use settings::Settings;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tauri::image::Image;
use tauri::menu::{Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::{TrayIcon, TrayIconBuilder};
use tauri::{AppHandle, Emitter, Manager, WebviewUrl, WebviewWindowBuilder};

const TRAY_ON: &[u8] = include_bytes!("../icons/tray-on.png");
const TRAY_OFF: &[u8] = include_bytes!("../icons/tray-off.png");

enum Job {
    Utterance(Vec<f32>),
    /// Claude's live mode: audio keeps arriving on this channel until the sentence ends.
    Live(Receiver<Vec<f32>>),
    Test(Vec<f32>),
}

pub struct State {
    pub settings: Mutex<Settings>,
    listening: AtomicBool,
    capture: Mutex<Option<audio::Capture>>,
    jobs: Sender<Job>,
    recording: Mutex<Option<output::Recording>>,
    tray: Mutex<Option<TrayIcon>>,
    test_buffer: Mutex<Option<Vec<f32>>>,
    download_cancel: AtomicBool,
}

#[derive(Clone, Serialize)]
struct Toast {
    text: String,
    seconds: f32,
}

fn toast(app: &AppHandle, text: impl Into<String>, seconds: f32) {
    let _ = app.emit_to("waves", "toast", Toast { text: text.into(), seconds });
}

// ---------- Listening ----------

fn set_listening(app: &AppHandle, on: bool) {
    let state = app.state::<State>();
    if on == state.listening.load(Ordering::SeqCst) {
        return;
    }
    if on {
        let (tx, rx) = mpsc::channel::<Vec<f32>>();
        match audio::Capture::start(tx) {
            Ok(c) => {
                *state.capture.lock().unwrap() = Some(c);
                state.listening.store(true, Ordering::SeqCst);
                spawn_vad(app.clone(), rx);
                toast(app, "Listening", 1.2);
            }
            Err(e) => {
                toast(app, format!("Microphone error: {e}"), 4.0);
                return;
            }
        }
    } else {
        state.listening.store(false, Ordering::SeqCst);
        if let Some(c) = state.capture.lock().unwrap().take() {
            c.stop();
        }
        toast(app, "Paused", 1.2);
    }
    let _ = app.emit_to("waves", "listening", on);
    refresh_tray(app);
}

fn toggle(app: &AppHandle) {
    let on = app.state::<State>().listening.load(Ordering::SeqCst);
    set_listening(app, !on);
}

/// Voice activity detection: an adaptive noise floor and 0.5 s of pre-roll. Claude streams while you
/// talk; for other engines each finished phrase goes to the transcription worker.
fn spawn_vad(app: AppHandle, rx: Receiver<Vec<f32>>) {
    std::thread::Builder::new()
        .name("saysy-vad".into())
        .spawn(move || {
            let state = app.state::<State>();
            let mut floor: f32 = -55.0;
            let mut preroll: Vec<f32> = Vec::new();
            let mut utter: Option<Vec<f32>> = None;
            let mut live: Option<Sender<Vec<f32>>> = None;
            let mut loud_run = 0;
            let mut voiced = 0;
            let mut last_voice = Instant::now();
            let mut started = Instant::now();
            let mut last_emit = Instant::now();
            let mut smooth: f32 = 0.0;
            while let Ok(chunk) = rx.recv() {
                if !state.listening.load(Ordering::SeqCst) {
                    break;
                }
                // Self-test recording from Settings.
                if let Some(buf) = state.test_buffer.lock().unwrap().as_mut() {
                    buf.extend_from_slice(&chunk);
                }
                let db = audio::level_db(&chunk);
                let threshold = (floor + 12.0).max(-52.0);
                let is_voice = db > threshold;
                let now = Instant::now();
                let target = ((db + 60.0) / 45.0).clamp(0.0, 1.0);
                smooth = if target > smooth { smooth * 0.4 + target * 0.6 } else { smooth * 0.85 + target * 0.15 };
                if now.duration_since(last_emit) > Duration::from_millis(33) {
                    let _ = app.emit_to("waves", "level", (smooth, utter.is_some()));
                    last_emit = now;
                }
                match utter.as_mut() {
                    Some(buf) => {
                        buf.extend_from_slice(&chunk);
                        if let Some(tx) = &live {
                            let _ = tx.send(chunk.clone());
                        }
                        if is_voice {
                            last_voice = now;
                            voiced += 1;
                        }
                        // Live: text is already being typed as it comes, so only a pause (or 110 s) ends it.
                        if live.is_some() {
                            if now.duration_since(last_voice) > Duration::from_millis(900) || now.duration_since(started) > Duration::from_secs(110) {
                                utter = None;
                                live = None; // Closing the channel ends the stream.
                                loud_run = 0;
                            }
                            continue;
                        }
                        // Engines without streaming (Codex, local) get one phrase at a time, so text keeps up
                        // with you: a phrase ends on a 0.7 s pause, or on a short breath (0.3 s) once it is
                        // 2.5 s long, and at 8 s it is cut and the next starts at once.
                        let long = now.duration_since(started);
                        let quiet = now.duration_since(last_voice);
                        let hard_cut = long > Duration::from_secs(8);
                        if quiet > Duration::from_millis(700) || (long > Duration::from_millis(2500) && quiet > Duration::from_millis(300)) || hard_cut {
                            let pcm = utter.take().unwrap();
                            // Too little voice: a cough or a key click, not speech.
                            if voiced >= 4 && pcm.len() > audio::RATE as usize / 3 {
                                let _ = state.jobs.send(Job::Utterance(pcm));
                            }
                            loud_run = 0;
                            if hard_cut && quiet < Duration::from_millis(300) {
                                utter = Some(Vec::new());
                                started = now;
                                voiced = 0;
                            }
                        }
                    }
                    None => {
                        if !is_voice {
                            floor = if db < floor { floor * 0.8 + db * 0.2 } else { floor * 0.995 + db * 0.005 };
                        }
                        preroll.extend_from_slice(&chunk);
                        let keep = audio::RATE as usize / 2;
                        if preroll.len() > keep {
                            preroll.drain(..preroll.len() - keep);
                        }
                        loud_run = if is_voice { loud_run + 1 } else { 0 };
                        if loud_run >= 2 {
                            utter = Some(std::mem::take(&mut preroll));
                            let s = state.settings.lock().unwrap().clone();
                            if engines::effective(&s.engine, &s.local_model).0 == "claude" && state.test_buffer.lock().unwrap().is_none() {
                                let (tx, rx) = std::sync::mpsc::channel();
                                let _ = tx.send(utter.clone().unwrap_or_default());
                                let _ = state.jobs.send(Job::Live(rx));
                                live = Some(tx);
                            }
                            started = now;
                            last_voice = now;
                            voiced = loud_run;
                        }
                    }
                }
            }
            let _ = app.emit_to("waves", "level", (0.0f32, false));
        })
        .expect("vad thread");
}

/// One worker transcribes sentences in order, so text never arrives out of sequence.
fn spawn_worker(app: AppHandle, rx: Receiver<Job>) {
    std::thread::Builder::new()
        .name("saysy-worker".into())
        .spawn(move || {
            let mut warned_for: Option<String> = None;
            while let Ok(job) = rx.recv() {
                let s = app.state::<State>().settings.lock().unwrap().clone();
                match job {
                    Job::Utterance(pcm) => {
                        let _ = app.emit_to("waves", "busy", true);
                        let (engine, fell_back) = engines::effective(&s.engine, &s.local_model);
                        // Claude and Codex stand in for each other silently. Only a fall back to the
                        // on-device model (the counterpart of Apple on Mac) gets a one-time notice.
                        if fell_back && engine == "local" && warned_for.as_deref() != Some("local") {
                            toast(&app, "Claude and Codex aren't signed in. Using the local model for now.", 4.0);
                            warned_for = Some(engine.clone());
                        } else if !fell_back {
                            warned_for = None;
                        }
                        let r = engines::transcribe(&engine, &pcm, &s.language, &s.local_model);
                        let _ = app.emit_to("waves", "busy", false);
                        match r {
                            Ok(text) if !text.trim().is_empty() => handle_text(&app, &text, &s),
                            Ok(_) => {}
                            Err(e) => toast(&app, e.to_string(), 4.0),
                        }
                    }
                    Job::Live(rx) => {
                        let recording = app.state::<State>().recording.lock().unwrap().is_some();
                        let typing = s.type_into_fields && !recording;
                        let mut typer = engines::claude::LiveTyper::default();
                        typer.field_focused = focus::text_field_focused() == Some(true);
                        let r = engines::claude::stream(rx, &s.language, |partial| {
                            if typing {
                                if let Some(piece) = typer.next(partial) {
                                    let _ = output::type_text(&piece);
                                }
                            }
                        });
                        match r.text {
                            Ok(text) if text.trim().is_empty() => {}
                            Ok(text) => match typer.finish(&text) {
                                Some(rest) => {
                                    let _ = output::type_text(&rest);
                                }
                                None => handle_text(&app, &text, &s),
                            },
                            Err(e) => {
                                // Nothing typed and the stream failed: let the batch path try (it falls back to Codex).
                                if typer.is_empty() && r.audio.len() > audio::RATE as usize / 3 {
                                    let (engine, _) = engines::effective("codex", &s.local_model);
                                    match engines::transcribe(&engine, &r.audio, &s.language, &s.local_model) {
                                        Ok(text) if !text.trim().is_empty() => handle_text(&app, &text, &s),
                                        Ok(_) => {}
                                        Err(_) => toast(&app, e.to_string(), 4.0),
                                    }
                                } else {
                                    toast(&app, e.to_string(), 4.0);
                                }
                            }
                        }
                    }
                    Job::Test(pcm) => {
                        let started = Instant::now();
                        let r = engines::transcribe(&s.engine, &pcm, &s.language, &s.local_model);
                        let ms = started.elapsed().as_millis() as u64;
                        let payload = match r {
                            Ok(t) if t.is_empty() => serde_json::json!({"ok": false, "text": "Nothing was heard. Speak a little louder and try again.", "ms": ms}),
                            Ok(t) => serde_json::json!({"ok": true, "text": t, "ms": ms}),
                            Err(e) => serde_json::json!({"ok": false, "text": e.to_string(), "ms": ms}),
                        };
                        let _ = app.emit_to("settings", "test-result", payload);
                    }
                }
            }
        })
        .expect("worker thread");
}

fn handle_text(app: &AppHandle, text: &str, s: &Settings) {
    let state = app.state::<State>();
    let recording = state.recording.lock().unwrap().is_some();
    let focused = focus::text_field_focused() == Some(true);
    match commands::parse(text, recording, focused) {
        commands::Action::Type(t) if t.is_empty() => {}
        commands::Action::Type(t) => {
            let out = format!("{t} ");
            if s.type_into_fields {
                // Typing mode never touches the clipboard. If this desktop blocks typed input, say so.
                if !output::type_text(&out).unwrap_or(false) {
                    toast(app, "Saysy can't type here. Turn on Copy to clipboard in Settings to copy instead.", 4.0);
                }
            } else if output::copy_text_expiring(&out, 30).is_ok() {
                toast(app, "Copied. Press Ctrl+V", 2.0);
            }
        }
        commands::Action::Screenshot => {
            let _ = app.emit_to("waves", "hide-for-capture", true);
            std::thread::sleep(Duration::from_millis(150));
            let r = output::screenshot(s.type_into_fields);
            let _ = app.emit_to("waves", "hide-for-capture", false);
            match r {
                Ok(()) if s.type_into_fields => toast(app, "Screenshot pasted", 1.6),
                Ok(()) => toast(app, "Screenshot copied. Press Ctrl+V", 2.0),
                Err(e) => toast(app, e.to_string(), 4.0),
            }
        }
        commands::Action::StartRecording => match output::start_recording() {
            Ok(r) => {
                *state.recording.lock().unwrap() = Some(r);
                let _ = app.emit_to("waves", "recording", true);
                toast(app, "Recording. Say “stop” to finish.", 2.5);
                refresh_tray(app);
            }
            Err(e) => toast(app, e.to_string(), 4.0),
        },
        commands::Action::StopRecording => stop_recording(app),
        commands::Action::NewLine => {
            if s.type_into_fields {
                let _ = output::press_enter();
            } else {
                let _ = output::copy_text("\n");
            }
        }
        commands::Action::StopListening => set_listening(app, false),
    }
}

fn stop_recording(app: &AppHandle) {
    let state = app.state::<State>();
    let rec = state.recording.lock().unwrap().take();
    let _ = app.emit_to("waves", "recording", false);
    refresh_tray(app);
    if let Some(r) = rec {
        match output::stop_recording(r) {
            Ok(p) => {
                toast(app, "Recording saved. Its location is on your clipboard.", 3.0);
                if let Some(dir) = p.parent() {
                    let _ = open_path(dir);
                }
            }
            Err(e) => toast(app, e.to_string(), 4.0),
        }
    }
}

fn open_path(p: &std::path::Path) -> std::io::Result<()> {
    #[cfg(windows)]
    {
        std::process::Command::new("explorer").arg(p).spawn().map(|_| ())
    }
    #[cfg(not(windows))]
    {
        std::process::Command::new("xdg-open").arg(p).spawn().map(|_| ())
    }
}

// ---------- Tray ----------

fn refresh_tray(app: &AppHandle) {
    let state = app.state::<State>();
    let on = state.listening.load(Ordering::SeqCst);
    let rec = state.recording.lock().unwrap().is_some();
    let tray = state.tray.lock().unwrap().clone();
    if let Some(tray) = tray {
        if let Ok(img) = Image::from_bytes(if on { TRAY_ON } else { TRAY_OFF }) {
            let _ = tray.set_icon(Some(img));
        }
        let _ = tray.set_tooltip(Some(if on { "Saysy: listening" } else { "Saysy: paused" }));
        if let Ok(menu) = build_menu(app, on, rec) {
            let _ = tray.set_menu(Some(menu));
        }
    }
}

fn build_menu(app: &AppHandle, on: bool, rec: bool) -> tauri::Result<Menu<tauri::Wry>> {
    let status = MenuItem::with_id(app, "status", if on { "Saysy: listening" } else { "Saysy: paused" }, false, None::<&str>)?;
    let toggle = MenuItem::with_id(app, "toggle", if on { "Pause listening" } else { "Start listening" }, true, Some("CmdOrCtrl+Alt+D"))?;
    let settings = MenuItem::with_id(app, "settings", "Settings…", true, None::<&str>)?;
    let quit = MenuItem::with_id(app, "quit", "Quit Saysy", true, None::<&str>)?;
    let sep = PredefinedMenuItem::separator(app)?;
    let sep2 = PredefinedMenuItem::separator(app)?;
    if rec {
        let stop = MenuItem::with_id(app, "stoprec", "Stop recording", true, None::<&str>)?;
        Menu::with_items(app, &[&status, &toggle, &stop, &sep, &settings, &sep2, &quit])
    } else {
        Menu::with_items(app, &[&status, &toggle, &sep, &settings, &sep2, &quit])
    }
}

// ---------- Windows ----------

fn open_settings(app: &AppHandle) {
    if let Some(w) = app.get_webview_window("settings") {
        let _ = w.show();
        let _ = w.set_focus();
        return;
    }
    let _ = WebviewWindowBuilder::new(app, "settings", WebviewUrl::App("settings.html".into()))
        .title("Saysy Settings")
        .inner_size(520.0, 600.0)
        .min_inner_size(460.0, 400.0)
        .resizable(true)
        .center()
        .build();
}

fn create_waves(app: &AppHandle) {
    let (w, h) = (360.0, 110.0);
    let mut b = WebviewWindowBuilder::new(app, "waves", WebviewUrl::App("waves.html".into()))
        .title("Saysy")
        .inner_size(w, h)
        .decorations(false)
        .transparent(true)
        .always_on_top(true)
        .skip_taskbar(true)
        .resizable(false)
        .focused(false)
        .shadow(false)
        .visible(true);
    if let Some(m) = app.primary_monitor().ok().flatten() {
        let scale = m.scale_factor();
        let size = m.size().to_logical::<f64>(scale);
        let pos = m.position().to_logical::<f64>(scale);
        b = b.position(pos.x + (size.width - w) / 2.0, pos.y + size.height - h - 56.0);
    }
    if let Ok(win) = b.build() {
        let _ = win.set_ignore_cursor_events(true);
        let _ = win.set_focusable(false);
    }
}

// ---------- Commands for the Settings page ----------

#[tauri::command]
fn get_settings(state: tauri::State<State>) -> Settings {
    state.settings.lock().unwrap().clone()
}

#[tauri::command]
fn save_settings(app: AppHandle, state: tauri::State<State>, settings: Settings) {
    let s = settings.sanitized();
    s.save();
    #[cfg(feature = "local")]
    if s.engine != "local" {
        // Free the model's memory when it's not in use (runs on the worker thread next time).
    }
    *state.settings.lock().unwrap() = s;
    let _ = app.emit_to("settings", "settings-changed", ());
}

#[derive(Serialize)]
struct Status {
    listening: bool,
    claude_connected: bool,
    claude_expired: bool,
    codex_connected: bool,
    local_available: bool,
    models: Vec<serde_json::Value>,
    platform: &'static str,
    autostart: bool,
}

#[tauri::command]
fn get_status(app: AppHandle, state: tauri::State<State>) -> Status {
    use tauri_plugin_autostart::ManagerExt;
    Status {
        listening: state.listening.load(Ordering::SeqCst),
        claude_connected: engines::claude::token().is_some(),
        claude_expired: engines::claude::token_expired(),
        codex_connected: engines::codex::auth().is_some(),
        local_available: cfg!(feature = "local"),
        models: models::MODELS
            .iter()
            .map(|m| serde_json::json!({"id": m.id, "title": m.title, "note": m.note, "bytes": m.bytes, "installed": models::installed(m), "multilingual": m.multilingual}))
            .collect(),
        platform: if cfg!(windows) { "windows" } else { "linux" },
        autostart: app.autolaunch().is_enabled().unwrap_or(false),
    }
}

#[tauri::command]
fn set_autostart(app: AppHandle, on: bool) -> Result<(), String> {
    use tauri_plugin_autostart::ManagerExt;
    let m = app.autolaunch();
    if on { m.enable() } else { m.disable() }.map_err(|e| e.to_string())
}

#[tauri::command]
fn toggle_listening(app: AppHandle) {
    toggle(&app);
}

#[tauri::command]
fn connect(engine: String) -> Result<(), String> {
    // Opens a terminal with the sign-in command. If none can be opened, the page shows the command.
    // Login-only commands: they open the browser sign-in and never ask to trust a folder.
    let cmd = if engine == "codex" { "codex login" } else { "claude auth login" };
    // Run from Saysy's own empty folder, never the user's home folder.
    let dir = settings::app_dir().join("login");
    let _ = std::fs::create_dir_all(&dir);
    #[cfg(windows)]
    {
        std::process::Command::new("cmd").current_dir(&dir).args(["/C", "start", "cmd", "/K", cmd]).spawn().map(|_| ()).map_err(|e| e.to_string())
    }
    #[cfg(not(windows))]
    {
        for term in ["x-terminal-emulator", "gnome-terminal", "konsole", "xfce4-terminal", "xterm"] {
            let ok = if term == "gnome-terminal" {
                std::process::Command::new(term).current_dir(&dir).args(["--", "sh", "-c", &format!("{cmd}; exec $SHELL")]).spawn().is_ok()
            } else {
                std::process::Command::new(term).current_dir(&dir).args(["-e", &format!("sh -c '{cmd}; exec $SHELL'")]).spawn().is_ok()
            };
            if ok {
                return Ok(());
            }
        }
        Err(format!("Open a terminal and run: {cmd}"))
    }
}

/// Records 3 seconds from the mic and transcribes them with the current engine.
#[tauri::command]
fn test_engine(app: AppHandle) -> Result<(), String> {
    let state = app.state::<State>();
    let was_on = state.listening.load(Ordering::SeqCst);
    *state.test_buffer.lock().unwrap() = Some(Vec::new());
    if !was_on {
        set_listening(&app, true);
    }
    let app2 = app.clone();
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_secs(3));
        let state = app2.state::<State>();
        let pcm = state.test_buffer.lock().unwrap().take().unwrap_or_default();
        if !was_on {
            set_listening(&app2, false);
        }
        let _ = state.jobs.send(Job::Test(pcm));
    });
    Ok(())
}

#[tauri::command]
fn download_model(app: AppHandle, id: String) {
    let state = app.state::<State>();
    state.download_cancel.store(false, Ordering::SeqCst);
    std::thread::spawn(move || {
        let m = models::find(&id);
        let state = app.state::<State>();
        let r = models::download(
            m,
            |got, total| {
                let _ = app.emit_to("settings", "download-progress", (m.id, got, total));
            },
            &state.download_cancel,
        );
        let _ = app.emit_to("settings", "download-done", (m.id, r.err().map(|e| e.to_string())));
    });
}

#[tauri::command]
fn cancel_download(state: tauri::State<State>) {
    state.download_cancel.store(true, Ordering::SeqCst);
}

#[tauri::command]
fn remove_model(id: String) -> Result<(), String> {
    models::remove(models::find(&id)).map_err(|e| e.to_string())
}

// ---------- Self-test (no UI): saysy --selftest <claude|codex|local> <file.wav> [en|hi] ----------

pub fn selftest(args: &[String]) -> i32 {
    let engine = args.get(2).map(String::as_str).unwrap_or("claude");
    let file = args.get(3).cloned().unwrap_or_default();
    let lang = args.get(4).map(String::as_str).unwrap_or("en");
    let model = args.get(5).map(String::as_str).unwrap_or("multilingual");
    let pcm = match std::fs::read(&file).map_err(anyhow::Error::from).and_then(|b| audio::read_wav(&b)) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("could not read {file}: {e}");
            return 2;
        }
    };
    let t = Instant::now();
    match engines::transcribe(engine, &pcm, lang, model) {
        Ok(text) => {
            println!("{engine} ({} ms): {text}", t.elapsed().as_millis());
            0
        }
        Err(e) => {
            eprintln!("{engine} failed: {e}");
            1
        }
    }
}

// ---------- App ----------

pub fn run() {
    let _ = env_logger::try_init();
    let (jobs_tx, jobs_rx) = mpsc::channel::<Job>();
    let settings = Settings::load().sanitized();
    settings.save(); // write the file on first launch, so Settings always has one to read
    let start_on = settings.start_listening;
    let first_run = !settings.onboarded;

    tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| open_settings(app)))
        .plugin(tauri_plugin_autostart::init(tauri_plugin_autostart::MacosLauncher::LaunchAgent, None))
        .plugin(
            tauri_plugin_global_shortcut::Builder::new()
                .with_shortcuts(["CmdOrCtrl+Alt+D"])
                .expect("shortcut")
                .with_handler(|app, _shortcut, event| {
                    if event.state == tauri_plugin_global_shortcut::ShortcutState::Pressed {
                        toggle(app);
                    }
                })
                .build(),
        )
        .manage(State {
            settings: Mutex::new(settings),
            listening: AtomicBool::new(false),
            capture: Mutex::new(None),
            jobs: jobs_tx,
            recording: Mutex::new(None),
            tray: Mutex::new(None),
            test_buffer: Mutex::new(None),
            download_cancel: AtomicBool::new(false),
        })
        .invoke_handler(tauri::generate_handler![
            get_settings, save_settings, get_status, set_autostart, toggle_listening, connect, test_engine,
            download_model, cancel_download, remove_model
        ])
        .setup(move |app| {
            let handle = app.handle().clone();
            spawn_worker(handle.clone(), jobs_rx);
            let menu = build_menu(&handle, false, false)?;
            let tray = TrayIconBuilder::with_id("saysy")
                .icon(Image::from_bytes(TRAY_OFF)?)
                .tooltip("Saysy")
                .menu(&menu)
                .show_menu_on_left_click(true)
                .on_menu_event(|app, e| match e.id().as_ref() {
                    "toggle" => toggle(app),
                    "settings" => open_settings(app),
                    "stoprec" => stop_recording(app),
                    "quit" => {
                        let state = app.state::<State>();
                        if state.recording.lock().unwrap().is_some() {
                            stop_recording(app);
                        }
                        app.exit(0)
                    }
                    _ => {}
                })
                .build(app)?;
            *app.state::<State>().tray.lock().unwrap() = Some(tray);
            create_waves(&handle);
            if first_run {
                open_settings(&handle);
                let state = app.state::<State>();
                let mut s = state.settings.lock().unwrap();
                s.onboarded = true;
                s.save();
            }
            if start_on {
                set_listening(&handle, true);
            }
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("error while building Saysy")
        .run(|_app, event| {
            if let tauri::RunEvent::ExitRequested { api, code, .. } = event {
                // Closing the Settings window must not quit the tray app.
                if code.is_none() {
                    api.prevent_exit();
                }
            }
        });
}

#[allow(dead_code)]
fn _unused(_: Arc<()>) {}
