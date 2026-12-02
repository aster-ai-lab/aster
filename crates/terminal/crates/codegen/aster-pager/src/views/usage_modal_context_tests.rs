use super::{UsageInfoContext, UsageInfoModalState, UsageInfoTab, context_tab_lines};
use crate::scrollback::blocks::ContextInfoBlock;
use crate::theme::Theme;
use aster_shell::session::ContextInfo;

#[test]
fn narrow_context_tip_wraps_and_tracks_the_shell_warning() {
    let mut state = UsageInfoModalState::new(
        UsageInfoTab::ContextUsage,
        UsageInfoContext {
            session_id: Some("fixture".into()),
            usage_visible: true,
            chat_kind: false,
            billing_redirect_url: None,
            subscription_tier: None,
        },
    );
    let theme = Theme::default();
    for (used, expected) in [
        (79_000, "/model to switch window size."),
        (80_000, "/compact to free headroom."),
    ] {
        state.context = Some(ContextInfoBlock::new(
            ContextInfo::from_notification(used, 100_000),
            "fixture/gpt",
        ));
        let lines = context_tab_lines(&state, &theme, 40);
        assert!(lines.iter().all(|line| line.width() <= 40));
        let text = lines
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
            .join(" ");
        assert!(text.contains(expected), "{text}");
    }

    let mut snapshot = ContextInfo::from_notification(70_000, 100_000);
    snapshot.breakdown_available = true;
    snapshot.auto_compact_threshold_percent = 65;
    state.context = Some(ContextInfoBlock::new(snapshot, "fixture/gpt"));
    let lines = context_tab_lines(&state, &theme, 35);
    let text = lines
        .iter()
        .map(ToString::to_string)
        .collect::<Vec<_>>()
        .join(" ");
    assert!(
        text.contains("Auto-compact triggers next turn (at 65%)"),
        "{text}"
    );
    assert!(!text.contains("Tip:"), "{text}");
}
