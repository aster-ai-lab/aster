use super::{
    AgentState, TurnActivity, Watchers,
    tests::{buffer_text, idle_args, render_row},
};

#[test]
fn pending_thinking() {
    for (pending, expected) in [(true, "Waiting for input"), (false, "Thinking…")] {
        let mut args = idle_args(Watchers::default());
        args.state = &AgentState::TurnRunning;
        args.activity = &Some(TurnActivity::Thinking);
        args.is_pending_user_input = pending;
        let (out, buf) = render_row(args, 80);
        let text = buffer_text(&buf, buf.area);
        assert!(text.contains(expected), "{text}");
        assert!(out.cancel_button.is_some());
    }
}
