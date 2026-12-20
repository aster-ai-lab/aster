use super::*;

#[test]
fn narrow_status_labels_do_not_overwrite_each_other() {
    let _guard = crate::theme::cache::pin_theme();
    let area = Rect::new(0, 0, 25, 1);
    let mut buf = Buffer::empty(area);
    StatusBar::new("Context: 5.2k tokens")
        .center("Turn 2/3")
        .right("Review")
        .render(area, &mut buf);
    let text: String = buf.content().iter().map(|cell| cell.symbol()).collect();
    assert_eq!(text, "Context: 5.2k tok… Review");
}

#[test]
fn center_respects_right_label_and_wide_cells() {
    let _guard = crate::theme::cache::pin_theme();
    let area = Rect::new(0, 0, 14, 1);
    let mut buf = Buffer::empty(area);
    StatusBar::new("A")
        .center("Turn 2/3")
        .right("审查")
        .render(area, &mut buf);
    assert_eq!(buf[(3, 0)].symbol(), " ");
    assert_eq!(buf[(10, 0)].symbol(), "审");
    assert_eq!(buf[(12, 0)].symbol(), "查");
}
