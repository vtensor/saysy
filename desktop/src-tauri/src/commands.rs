//! Voice commands. A command runs only when it is the whole utterance (said on its own, then a pause).
//! Inside a longer sentence the same words are typed as text. With a text field focused, everything is
//! typed (even "screenshot"); only "new line" said on its own and "stop" during a screen recording still act.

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

/// True while `text` could still turn into a voice command ("new" could become "new line"), so live
/// typing holds it back. Once the words can't be a command, they are typed right away.
pub fn could_be_command(text: &str, field_focused: bool) -> bool {
    let n = normalize(text);
    if n.is_empty() {
        return true;
    }
    let lists: &[&[&str]] =
        if field_focused { &[NEW_LINE] } else { &[SCREENSHOT, START_REC, STOP_REC, NEW_LINE, STOP_LISTENING] };
    lists
        .iter()
        .flat_map(|l| l.iter())
        .map(|c| normalize(c))
        .any(|c| c == n || c.starts_with(&format!("{n} ")))
}

/// `recording` says whether a screen recording is running: a lone "stop" only means stop then.
/// `field_focused` is true when a text field has focus: screenshot and recording words are typed then.
pub fn parse(text: &str, recording: bool, field_focused: bool) -> Action {
    let n = normalize(text);
    let is = |list: &[&str]| list.iter().any(|c| normalize(c) == n);
    if n.is_empty() {
        return Action::Type(String::new());
    }
    if recording && is(STOP_REC) {
        return Action::StopRecording;
    }
    if field_focused {
        // In a text field only a lone "new line" (a pause before and after) presses Enter.
        return if is(NEW_LINE) { Action::NewLine } else { Action::Type(text.trim().to_string()) };
    }
    if is(STOP_LISTENING) {
        return Action::StopListening;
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
        assert_eq!(parse("Screenshot.", false, false), Action::Screenshot);
        assert_eq!(parse("Take a screenshot!", false, false), Action::Screenshot);
        assert_eq!(parse("स्क्रीनशॉट।", false, false), Action::Screenshot);
        assert_eq!(parse("Screen record.", false, false), Action::StartRecording);
        assert_eq!(parse("Start screen recording", false, false), Action::StartRecording);
        assert_eq!(parse("Stop.", true, false), Action::StopRecording);
        assert_eq!(parse("Stop recording.", true, false), Action::StopRecording);
        assert_eq!(parse("New line.", false, false), Action::NewLine);
        assert_eq!(parse("Stop listening.", false, false), Action::StopListening);
    }

    #[test]
    fn words_inside_sentences_are_typed() {
        assert_eq!(parse("I took a screenshot of the bug.", false, false), Action::Type("I took a screenshot of the bug.".into()));
        assert_eq!(parse("Please stop the car.", true, false), Action::Type("Please stop the car.".into()));
        assert_eq!(parse("We should screen record the demo tomorrow.", false, false), Action::Type("We should screen record the demo tomorrow.".into()));
    }

    #[test]
    fn stop_only_while_recording() {
        assert_eq!(parse("Stop.", false, false), Action::Type("Stop.".into()));
        assert_eq!(parse("Screen record.", true, false), Action::Type("Screen record.".into()));
    }

    #[test]
    fn focused_field_types_command_words() {
        assert_eq!(parse("Screenshot.", false, true), Action::Type("Screenshot.".into()));
        assert_eq!(parse("Take a screenshot", false, true), Action::Type("Take a screenshot".into()));
        assert_eq!(parse("Screen record.", false, true), Action::Type("Screen record.".into()));
        assert_eq!(parse("New line.", false, true), Action::NewLine);
        assert_eq!(parse("Put this on a new line.", false, true), Action::Type("Put this on a new line.".into()));
        assert!(could_be_command("new", true));
        assert!(!could_be_command("new idea", true));
        assert_eq!(parse("Stop listening.", false, true), Action::Type("Stop listening.".into()));
        assert_eq!(parse("Stop.", true, true), Action::StopRecording);
        assert!(!could_be_command("take a", true));
        assert!(!could_be_command("screen", true));
        assert!(could_be_command("take a", false));
    }
}
