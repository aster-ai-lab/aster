use super::{BlockContent, BlockContext, SystemMessageBlock};

#[test]
fn system_notes_keep_slash_commands_whole_when_they_fit() {
    let _guard = crate::theme::cache::pin_theme();
    let text = "TUI command /marketplace is unavailable with the Code backend. Use /help for available commands.";
    for width in 12..=32 {
        let ctx = BlockContext {
            width,
            mode: Default::default(),
            is_running: false,
            raw: false,
            max_lines: None,
            appearance: Default::default(),
            is_selected: false,
            cwd: None,
        };
        let output = SystemMessageBlock::new(text).output(&ctx);
        let lines: Vec<_> = output.lines.iter().map(|l| l.content.to_string()).collect();
        assert!(
            output
                .lines
                .iter()
                .all(|l| l.content.width() <= usize::from(width))
        );
        for cmd in ["/marketplace", "/help"] {
            assert!(lines.iter().any(|l| l.contains(cmd)), "{width}: {lines:?}");
        }
        assert_eq!(lines.join(" "), text);
    }
}
