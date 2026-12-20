use super::is_input_frame;

#[test]
fn welcome_readiness_uses_the_input_placeholder_instead_of_its_decoration() {
    for input in [
        "→ Type a message...",
        "❯ Type a message...",
        "Type a message...",
    ] {
        assert!(is_input_frame(&format!("Aster 0.1.6\n{input}\nmock/gpt")));
    }
}

#[test]
fn welcome_readiness_refuses_partial_and_error_frames() {
    for screen in [
        "",
        "Aster 0.1.6\nLoading...",
        "→ Type a message...",
        "Aster failed to launch: missing configuration",
        "Add a follow-up",
    ] {
        assert!(!is_input_frame(screen), "unexpected ready frame: {screen}");
    }
}

#[test]
fn a_resumed_session_uses_its_follow_up_composer_and_product_key_hints() {
    assert!(is_input_frame(
        "→ Add a follow-up\nmock/gpt\nShift+Tab:mode  │  Ctrl+.:shortcuts"
    ));
}

#[test]
fn synchronized_card_is_not_ready_when_a_read_ends_after_its_title() {
    let mut bytes = b"welcome".to_vec();
    assert!(super::frame_is_complete(&bytes));
    bytes.extend_from_slice(b"\x1b[?2026hAster form");
    assert!(!super::frame_is_complete(&bytes));
    bytes.extend_from_slice(b"Name Amount\x1b[?2026");
    assert!(!super::frame_is_complete(&bytes));
    bytes.push(b'l');
    assert!(super::frame_is_complete(&bytes));
    bytes.extend_from_slice(b"\x1b[?2026hnext");
    assert!(!super::frame_is_complete(&bytes));
}
