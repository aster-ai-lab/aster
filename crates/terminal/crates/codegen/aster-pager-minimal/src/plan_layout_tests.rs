use super::*;
use PlanApprovalFocus::*;

fn paint(width: u16, height: u16, focus: PlanApprovalFocus, text: &str) -> String {
    let mut agent = minimal_api::test_agent_view(Some("s1"), std::env::temp_dir());
    agent.prompt.set_text(text);
    let area = Rect::new(0, 1, width, height);
    let mut buf = Buffer::empty(Rect::new(0, 0, width, height + 1));
    buf.set_string(0, 0, "Previous line", Style::default());
    render_strip(
        &mut buf,
        area,
        &mut agent,
        &Theme::current(),
        focus,
        true,
        false,
    );
    crate::buffer_text(&buf)
}

#[test]
fn single_row_revision_leaves_previous_line_intact() {
    let text = paint(24, 1, Prompt, "请补充测试");
    let mut rows = text.lines();
    assert_eq!(rows.next().unwrap().trim_end(), "Previous line");
    assert_eq!(rows.next().unwrap().replace(' ', ""), "请补充测试");
}

#[test]
fn comment_editor_displays_the_draft() {
    let text = paint(32, 3, Commenting, "查看边距");
    assert!(text.replace(' ', "").contains("查看边距"), "{text}");
}

#[test]
fn preview_discloses_quit_and_empty_revision_uses_a_to_approve() {
    for width in [20, 24, 32, 40, 80] {
        let preview = paint(width, 2, Preview, "");
        assert!(preview.contains("q quit"), "{preview}");
        let prompt = paint(width, 3, Prompt, "");
        assert!(prompt.contains("a approve"), "{prompt}");
        assert!(!prompt.contains("enter approve"));
    }
}
