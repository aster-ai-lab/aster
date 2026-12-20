use super::{
    KeyCode, KeyEvent, KeyModifiers, OverlayAction, OverlayState, handle_overlay_key,
    handle_overlay_nav_key,
};

#[test]
fn fullscreen_exit_preserves_the_requested_focus_target() {
    for (key, action) in [
        (KeyCode::Tab, OverlayAction::FocusScrollback),
        (KeyCode::Char(' '), OverlayAction::FocusPrompt),
        (KeyCode::Esc, OverlayAction::Changed),
        (KeyCode::Char('q'), OverlayAction::Changed),
    ] {
        let mut state = OverlayState::hidden();
        assert_eq!(state.toggle(), OverlayAction::Changed);
        assert!(state.visible && state.focused);
        let full = KeyEvent::new(KeyCode::Char('f'), KeyModifiers::CONTROL);
        assert_eq!(
            handle_overlay_key(&mut state, &full),
            Some(OverlayAction::Changed)
        );
        assert!(state.fullscreen);
        let nav = KeyEvent::new(key, KeyModifiers::NONE);
        assert_eq!(handle_overlay_key(&mut state, &nav), None);
        assert_eq!(handle_overlay_nav_key(&mut state, &nav), Some(action));
        assert!(state.visible && !state.fullscreen);
        if action == OverlayAction::Changed {
            assert!(state.focused);
            assert_eq!(handle_overlay_nav_key(&mut state, &nav), Some(action));
        } else {
            assert!(!state.focused);
            state.toggle();
            assert!(state.visible && state.focused);
            state.toggle();
        }
        assert!(!state.visible && !state.focused && !state.fullscreen);
    }
}

#[test]
fn ctrl_q_remains_available_to_application() {
    let mut state = OverlayState::visible();
    state.toggle();
    let quit = KeyEvent::new(KeyCode::Char('q'), KeyModifiers::CONTROL);
    assert_eq!(handle_overlay_nav_key(&mut state, &quit), None);
    assert!(state.visible && state.focused);
}
