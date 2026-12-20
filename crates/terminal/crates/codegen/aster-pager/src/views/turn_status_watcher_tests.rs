use super::{
    AgentState, Watchers,
    tests::{buffer_text, idle_args, render_row},
};
use unicode_width::UnicodeWidthStr;

#[test]
fn compact_cue_keeps_whole_counts_and_exact_hit_area() {
    let watchers = Watchers {
        subagents: 1,
        ..Watchers::default()
    };
    for (width, expected) in [
        (22, "1 subagent running"),
        (15, "1 subagent"),
        (26, "1 subagent still running"),
    ] {
        let (out, buf) = render_row(idle_args(watchers), width);
        let text = buffer_text(&buf, buf.area);
        assert!(text.trim_end().ends_with(expected), "{text}");
        assert_eq!(
            usize::from(out.watching_cue.unwrap().width),
            text.trim_end().width()
        );
    }
}

#[test]
fn compact_parked_queue_obeys_sendability() {
    for sendable in [false, true] {
        let mut args = idle_args(Watchers {
            commands: 1,
            ..Watchers::default()
        });
        args.parked = true;
        args.state = &AgentState::TurnRunning;
        args.held_queue = 3;
        args.held_queue_top_sendable = sendable;
        let (_, buf) = render_row(args, 36);
        let text = buffer_text(&buf, buf.area);
        let expected = if sendable {
            "1 command · 3 queued, Enter sends"
        } else {
            "1 command still running · 3 queued"
        };
        assert!(text.trim_end().ends_with(expected), "{text}");
    }
}

#[test]
fn narrow_sendable_queue_remains_distinct_from_a_held_queue() {
    let watchers = Watchers {
        commands: 1,
        subagents: 1,
        ..Watchers::default()
    };
    for width in [26, 32] {
        for sendable in [true, false] {
            let mut args = idle_args(watchers);
            args.parked = true;
            args.state = &AgentState::TurnRunning;
            args.held_queue = 3;
            args.held_queue_top_sendable = sendable;
            let (_, buf) = render_row(args, width);
            let text = buffer_text(&buf, buf.area);
            assert!(text.contains("3 queued"), "{text}");
            assert_eq!(
                text.contains('↵') || text.contains("Enter sends"),
                sendable,
                "{text}"
            );
            if !crate::glyphs::is_legacy_windows_console() {
                assert!(text.contains("2 running"), "{text}");
            }
        }
    }
}
