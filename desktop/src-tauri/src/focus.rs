//! Whether a text field has keyboard focus. With one focused, Saysy types everything it hears;
//! voice commands like "screenshot" only run when nothing editable is focused.

/// Some(true) when an editable text field has focus, Some(false) when something else does,
/// None when this desktop can't tell (Linux), which keeps the said-alone command rule.
#[cfg(windows)]
pub fn text_field_focused() -> Option<bool> {
    use uiautomation::patterns::UIValuePattern;
    use uiautomation::types::ControlType;
    use uiautomation::UIAutomation;
    let auto = UIAutomation::new().ok()?;
    let el = auto.get_focused_element().ok()?;
    let ct = el.get_control_type().ok()?;
    if matches!(ct, ControlType::Edit | ControlType::Document | ControlType::ComboBox) {
        return Some(true);
    }
    if let Ok(v) = el.get_pattern::<UIValuePattern>() {
        if let Ok(ro) = v.is_readonly() {
            return Some(!ro);
        }
    }
    Some(false)
}

#[cfg(not(windows))]
pub fn text_field_focused() -> Option<bool> {
    None
}
