use super::*;
use ratatui::style::{Color, Modifier};

#[test]
fn clearing_a_gutter_removes_stale_reverse_and_underline() {
    let area = Rect::new(3, 2, 5, 2);
    let mut buf = Buffer::empty(area);
    let highlight = Style::default()
        .fg(Color::White)
        .add_modifier(Modifier::REVERSED | Modifier::UNDERLINED);
    for y in area.y..area.bottom() {
        buf.set_string(area.x, y, "abcde", highlight);
    }
    fill_bg_spaces(&mut buf, Rect::new(4, 2, 3, 2), Color::Blue);
    for y in area.y..area.bottom() {
        for x in 4..7 {
            let cell = &buf[(x, y)];
            assert_eq!(cell.symbol(), " ");
            assert_eq!(cell.bg, Color::Blue);
            assert!(cell.modifier.is_empty());
        }
        assert_eq!(buf[(3, y)].symbol(), "a");
        assert_eq!(buf[(7, y)].symbol(), "e");
        assert!(buf[(7, y)].modifier.contains(Modifier::REVERSED));
    }
}

#[test]
fn timestamp_hover_keeps_message_text_visible() {
    let theme = Theme::current();
    for width in [30, 36, 48, 80] {
        for entry in [
            ScrollbackEntry::new(RenderBlock::agent_message("消息内容".repeat(20))),
            ScrollbackEntry::new(RenderBlock::user_prompt("0123456789".repeat(10))),
        ] {
            let renderer = EntryRenderer::new(&entry, &theme);
            let area = Rect::new(0, 0, width, renderer.desired_height(width));
            let mut normal = Buffer::empty(area);
            renderer.render(area, &mut normal);
            let mut hovered = Buffer::empty(area);
            let row = (0..area.height)
                .find(|&y| (0..width).any(|x| matches!(normal[(x, y)].symbol(), "消" | "0")))
                .unwrap();
            let right = width - renderer.appearance().scrollback.layout.block_pad_right;
            let gutter = renderer.timestamp_reserved(width - renderer.chrome_width());
            EntryRenderer::new(&entry, &theme)
                .with_mouse_pos(Some((right - 3, row)))
                .render(area, &mut hovered);
            for x in 0..right - gutter {
                assert_eq!(
                    normal[(x, row)],
                    hovered[(x, row)],
                    "width {width}, column {x}"
                );
            }
        }
    }
}
