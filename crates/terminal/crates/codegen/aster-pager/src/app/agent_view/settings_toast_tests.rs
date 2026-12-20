mod settings_toast_tests {
    use super::{draw_script_for, find, make_agent};
    use crate::settings::{PagerLocalSnapshot, SettingsRegistry};
    use crate::views::modal::ActiveModal;
    use crate::views::settings_modal::SettingsModalState;
    use aster_shell::agent::config::UiConfig;
    use std::sync::Arc;

    #[test]
    fn settings_toast_stays_inside_the_popup_and_preserves_controls() {
        let _guard = crate::theme::cache::pin_theme();
        let mut agent = make_agent();
        agent.active_modal = Some(ActiveModal::Settings {
            state: Box::new(SettingsModalState::new(
                Arc::new(SettingsRegistry::defaults()),
                UiConfig::default(),
                PagerLocalSnapshot::default(),
            )),
        });
        for rows in [34, 12, 34] {
            agent.toast = None;
            let before = draw_script_for(&mut agent, "", rows);
            agent.show_toast("Saved (restart to apply)");
            let after = draw_script_for(&mut agent, "", rows);
            let (x, y) = find(&after, "Saved (restart to apply)").expect("visible feedback");
            let Some(ActiveModal::Settings { state }) = &agent.active_modal else {
                panic!("missing settings");
            };
            let popup = state.window.popup_area.expect("visible popup");
            assert!(x > popup.left() && x + 24 < popup.right());
            assert!(y > popup.top() && y < popup.bottom());
            for row in 0..rows {
                for col in 0..80 {
                    if row != y || col <= popup.left() || col >= popup.right() - 1 {
                        assert_eq!(before[(col, row)], after[(col, row)]);
                    }
                }
            }
        }
    }
}
