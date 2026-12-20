use super::*;
use aster_pager::views::suggestion_controller::CompletionItemParsed;

#[test]
fn short_dropdown_preserves_selection_without_overwriting_status() {
    let mut prompt = PromptWidget::new();
    let dropdown = &mut minimal_api::prompt_suggestions_mut(&mut prompt).dropdown;
    dropdown.open = true;
    dropdown.items = ["first", "middle", "last"]
        .into_iter()
        .map(|s| CompletionItemParsed {
            display: s.into(),
            insert_text: s.into(),
            ..Default::default()
        })
        .collect();
    dropdown.selected = 2;
    let mut buf = Buffer::empty(Rect::new(0, 0, 48, 8));
    let theme = Theme::terminal_default();
    buf.set_string(0, 7, "status", ratatui::style::Style::default());
    render(
        &mut buf,
        Rect::new(0, 0, 48, 7),
        Rect::new(0, 3, 48, 1),
        &mut prompt,
        &LayoutConfig::default(),
        true,
        &theme,
    );
    let row = |y| {
        (0..48u16)
            .map(|x| buf.cell((x, y)).unwrap().symbol())
            .collect::<String>()
    };
    assert!(row(5).contains("last"), "{}", row(5));
    assert_eq!(row(7).trim(), "status");
}
