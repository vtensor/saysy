//! Voice commands. A command runs only when it is the whole utterance (said on its own, then a pause).
//! Inside a longer sentence the same words are typed as text.

#[derive(Debug, PartialEq, Eq)]
pub enum Action {
    Type(String),
    Screenshot,
    StartRecording,
    StopRecording,
    NewLine,
    StopListening,
}

pub fn normalize(s: &str) -> String {
    let lower = s.to_lowercase();
    let cleaned: String = lower
        .chars()
        .map(|c| if c.is_alphanumeric() || c.is_whitespace() || is_devanagari_mark(c) { c } else { ' ' })
        .collect();
    cleaned.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn is_devanagari_mark(c: char) -> bool {
    ('\u{0900}'..='\u{097F}').contains(&c) && c != '\u{0964}' && c != '\u{0965}'
}

const SCREENSHOT: &[&str] = &[
    "screenshot", "screen shot", "take screenshot", "take a screenshot", "take screen shot", "take a screen shot",
    "capture screen", "capture the screen", "स्क्रीनशॉट", "स्क्रीन शॉट", "स्क्रीनशॉट लो", "स्क्रीनशॉट लो",
];
const START_REC: &[&str] = &[
    "screen record", "screen recording", "record screen", "record the screen", "start screen recording",
    "start recording", "start screen record", "start recording the screen", "स्क्रीन रिकॉर्ड", "स्क्रीन रिकॉर्डिंग",
];
const STOP_REC: &[&str] = &["stop", "stop recording", "stop screen recording", "stop the recording", "end recording", "स्टॉप"];
const NEW_LINE: &[&str] = &["new line", "newline", "next line", "न्यू लाइन"];
const STOP_LISTENING: &[&str] = &["stop listening", "stop dictation", "pause listening", "pause dictation"];

/// `recording` says whether a screen recording is running: a lone "stop" only means stop then.
pub fn parse(text: &str, recording: bool) -> Action {
    let n = normalize(text);
    let is = |list: &[&str]| list.iter().any(|c| normalize(c) == n);
    if n.is_empty() {
        return Action::Type(String::new());
    }
    if is(STOP_LISTENING) {
        return Action::StopListening;
    }
    if recording && is(STOP_REC) {
        return Action::StopRecording;
    }
    if !recording && is(START_REC) {
        return Action::StartRecording;
    }
    if is(SCREENSHOT) {
        return Action::Screenshot;
    }
    if is(NEW_LINE) {
        return Action::NewLine;
    }
    Action::Type(text.trim().to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn standalone_commands() {
        assert_eq!(parse("Screenshot.", false), Action::Screenshot);
        assert_eq!(parse("Take a screenshot!", false), Action::Screenshot);
        assert_eq!(parse("स्क्रीनशॉट।", false), Action::Screenshot);
        assert_eq!(parse("Screen record.", false), Action::StartRecording);
        assert_eq!(parse("Start screen recording", false), Action::StartRecording);
        assert_eq!(parse("Stop.", true), Action::StopRecording);
        assert_eq!(parse("Stop recording.", true), Action::StopRecording);
        assert_eq!(parse("New line.", false), Action::NewLine);
        assert_eq!(parse("Stop listening.", false), Action::StopListening);
    }

    #[test]
    fn words_inside_sentences_are_typed() {
        assert_eq!(parse("I took a screenshot of the bug.", false), Action::Type("I took a screenshot of the bug.".into()));
        assert_eq!(parse("Please stop the car.", true), Action::Type("Please stop the car.".into()));
        assert_eq!(parse("We should screen record the demo tomorrow.", false), Action::Type("We should screen record the demo tomorrow.".into()));
    }

    #[test]
    fn stop_only_while_recording() {
        assert_eq!(parse("Stop.", false), Action::Type("Stop.".into()));
        assert_eq!(parse("Screen record.", true), Action::Type("Screen record.".into()));
    }
}
