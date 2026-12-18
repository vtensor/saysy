//! Runs only with SAYSY_MOCK_WS set (a local mock of the live speech service).
use std::time::{Duration, Instant};

#[test]
fn live_stream_types_while_talking() {
    let Ok(base) = std::env::var("SAYSY_MOCK_WS") else { return };
    std::env::set_var("VOICE_STREAM_BASE_URL", base);
    std::env::set_var("CLAUDE_CODE_OAUTH_TOKEN", "test");
    let (tx, rx) = std::sync::mpsc::channel::<Vec<f32>>();
    let feeder = std::thread::spawn(move || {
        for _ in 0..60 { // 6 s of audio in real time
            tx.send(vec![0.1f32; 1600]).unwrap();
            std::thread::sleep(Duration::from_millis(100));
        }
    });
    let start = Instant::now();
    let mut sent = String::new();
    let mut typed: Vec<(u128, String)> = Vec::new();
    let r = saysy_lib::engines::claude::stream(rx, "en", |p| {
        if let Some(piece) = saysy_lib::engines::claude::next_piece(p, &mut sent) {
            typed.push((start.elapsed().as_millis(), piece));
        }
    });
    feeder.join().unwrap();
    let text = r.text.unwrap();
    let rest = saysy_lib::engines::claude::final_piece(&text, &sent).unwrap();
    let whole: String = typed.iter().map(|t| t.1.clone()).collect::<String>() + &rest;
    println!("pieces: {typed:?}\nfinal rest: {rest:?}\nfinished at {} ms", start.elapsed().as_millis());
    assert_eq!(whole, text);
    assert!(typed.len() >= 3, "should type in several pieces while talking");
    assert!(typed[0].0 < 3500, "first words should come within 3.5 s");
    assert_eq!(r.audio.len(), 60 * 1600);
}
