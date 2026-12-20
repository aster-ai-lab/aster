use super::*;

#[test]
fn compact_menu_keeps_the_label_and_reserves_the_import_control() {
    let theme = Theme::default();
    for width in 1..=40 {
        let area = Rect::new(2, 1, width, 2);
        let mut buf = Buffer::empty(area);
        let rows = render_menu(
            area,
            &mut buf,
            &theme,
            &[("ctrl+i  [x]", "Import"), ("ctrl+q", "Quit")],
            None,
            None,
            0,
        );
        for (row, first) in rows.iter().zip(["I", "Q"]) {
            if width > 1 {
                assert_eq!(buf[(row.x, row.y)].symbol(), first);
            }
        }
        if let Some(rect) = import_dismiss_rect(rows[0]) {
            for (x, glyph) in (rect.x..rect.right()).zip(["[", "x", "]"]) {
                assert_eq!(buf[(x, rect.y)].symbol(), glyph);
            }
        }
    }
}

#[test]
fn short_welcome_keeps_actions_before_decorative_rows() {
    for height in 6..=13 {
        let layout = WelcomeLayout::compute(WelcomeLayoutInput {
            content_area: Rect::new(0, 0, 8, height),
            menu_height: 5,
            ..Default::default()
        });
        assert_eq!(layout.menu.height, (height - PROMPT_HEIGHT).min(5));
        assert_eq!(layout.prompt.height, PROMPT_HEIGHT);
        assert!(layout.menu.bottom() <= layout.prompt.top());
        assert!(layout.prompt.bottom() <= height);
    }
}
