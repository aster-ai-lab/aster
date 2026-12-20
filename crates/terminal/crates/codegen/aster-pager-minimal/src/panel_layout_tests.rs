use super::*;

#[test]
fn hints_fit_after_padding_and_preserve_the_next_cell() {
    let theme = Theme::terminal_default();
    for width in 0..=100 {
        let row = Rect::new(1, 0, width, 1);
        let available = width.saturating_sub(1);
        for hint in [
            mcps_footer(available),
            minimal_api::picker_footer(available),
        ] {
            assert!(Span::raw(hint).width() <= usize::from(available));
            if width >= 4 {
                assert!(hint.contains("esc"));
            }
            let mut buf = Buffer::empty(Rect::new(0, 0, width + 2, 1));
            buf[(row.right(), 0)].set_symbol("|");
            render_dim_line(&mut buf, row, &theme, hint);
            assert_eq!(buf[(row.right(), 0)].symbol(), "|");
            render_dim_line(&mut buf, row, &theme, &"x".repeat(102));
            assert_eq!(buf[(row.right(), 0)].symbol(), "|");
        }
    }
    assert_eq!(minimal_api::picker_footer(23), "↑/↓ · enter · esc");
    assert_eq!(mcps_footer(23), "↑↓ space r enter esc");
}

#[test]
fn short_panels_respect_the_ceiling_and_narrow_titles_keep_the_margin() {
    let theme = Theme::terminal_default();
    let mut agent = minimal_api::test_agent_view(Some("s1"), std::path::PathBuf::from("/tmp/repo"));
    for (kind, title) in [(ListPanel::Resume, "Resume"), (ListPanel::Mcps, "MCP")] {
        for h in 1..=4 {
            let area = Rect::new(1, 1, 8, h);
            assert!(panel_height(&agent, kind, 8, h) <= h);
            let mut buf = Buffer::empty(Rect::new(0, 0, 12, 7));
            buf[(area.right(), 1)].set_symbol("|");
            buf[(2, area.bottom())].set_symbol("-");
            render(&mut buf, area, &mut agent, kind, &theme);
            let line = (area.x..area.right())
                .map(|x| buf[(x, 1)].symbol())
                .collect::<String>();
            assert_eq!(line.trim_end(), format!(" {title}"));
            assert_eq!(buf[(area.right(), 1)].symbol(), "|");
            assert_eq!(buf[(2, area.bottom())].symbol(), "-");
        }
    }
}

#[test]
fn short_resume_keeps_the_selected_session_above_the_footer() {
    let theme = Theme::terminal_default();
    for h in 3..=5 {
        let mut agent = tests::with_resume(vec![tests::session_entry("alpha")]);
        let area = Rect::new(0, 0, 36, h);
        let mut buf = Buffer::empty(area);
        render(&mut buf, area, &mut agent, ListPanel::Resume, &theme);
        let line = |y| {
            (0..area.width)
                .map(|x| buf[(x, y)].symbol())
                .collect::<String>()
        };
        assert!(line(h - 2).contains("alpha"), "{h}: {}", line(h - 2));
        assert!(line(h - 1).contains("esc"));
    }
}
