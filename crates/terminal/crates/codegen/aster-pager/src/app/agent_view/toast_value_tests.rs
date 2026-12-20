use super::draw_toast;
use ratatui::{buffer::Buffer, layout::Rect};

#[test]
fn toast_value_wraps_in_an_empty_pair_of_rows_only() {
    let theme = crate::theme::Theme::current();
    let area = Rect::new(3, 1, 18, 4);
    let mut buf = Buffer::empty(area);
    buf[(14, 4)].set_symbol("x");
    let rect = draw_toast(&mut buf, area, "✓ Theme: Aster Day", &theme).unwrap();
    assert_eq!(rect, Rect::new(9, 2, 11, 2));
    let row = |y| {
        (rect.x..rect.right())
            .map(|x| buf[(x, y)].symbol())
            .collect::<String>()
    };
    assert_eq!(row(2).trim(), "✓ Theme:");
    assert_eq!(row(3).trim(), "Aster Day");
    assert_eq!(buf[(14, 4)].symbol(), "x");
    let rect = draw_toast(&mut buf, area, "✓ Theme: Aster Day", &theme).unwrap();
    assert_eq!(rect.height, 1);
    assert!(rect.right() < area.right());
}
