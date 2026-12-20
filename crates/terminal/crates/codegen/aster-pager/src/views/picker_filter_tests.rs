use super::*;
use crossterm::event::{Event, KeyModifiers, MouseButton, MouseEvent, MouseEventKind};

fn click(x: u16, y: u16) -> Event {
    Event::Mouse(MouseEvent {
        kind: MouseEventKind::Down(MouseButton::Left),
        column: x,
        row: y,
        modifiers: KeyModifiers::NONE,
    })
}

#[test]
fn filter_and_query_have_distinct_hit_regions() {
    let theme = Theme::default();
    let mut config = super::tests::cfg(true, false);
    config.title = Some("Resume session");
    for width in [10, 18, 26, 36, 80] {
        let area = Rect::new(3, 2, width, 12);
        let mut state = PickerState::with_mode(PickerMode::FullScreen);
        for label in ["Aster Code", "Local", "Disabled"] {
            config.filter_label = Some(label);
            let mut buf = Buffer::empty(area);
            let hit = render_picker(&mut buf, area, &theme, &mut state, &[], &config, false, 0);
            let search = hit.search_bar;
            let filter = hit.filter_rect.unwrap();
            assert_eq!(search.right() + 1, filter.x);
            assert_eq!(buf[(search.right(), filter.y)].symbol(), " ");
            assert_eq!(buf[(filter.right() - 1, filter.y)].symbol(), "f");
            state.hit_areas = Some(hit);
            for x in filter.x..filter.right() {
                assert!(matches!(
                    handle_picker_input(&click(x, filter.y), &mut state, 0, &config),
                    PickerOutcome::FilterCycled
                ));
                assert!(!state.search_active);
            }
            let _ =
                handle_picker_input(&click(search.right() - 1, search.y), &mut state, 0, &config);
            assert!(state.search_active);
            state.set_query("很长的中文搜索测试 abcdefg");
            let active = render_picker(&mut buf, area, &theme, &mut state, &[], &config, false, 0);
            assert_eq!(active.filter_rect, Some(filter));
            assert_eq!(buf[(search.right(), filter.y)].symbol(), " ");
            assert_eq!(buf[(filter.right() - 1, filter.y)].symbol(), "f");
            state.search_active = false;
            state.clear_query();
        }
        config.filter_label = None;
        let restored = render_picker(
            &mut Buffer::empty(area),
            area,
            &theme,
            &mut state,
            &[],
            &config,
            false,
            0,
        );
        assert_eq!(restored.search_bar.width, width - 2);
        assert!(restored.filter_rect.is_none() && state.filter_area.is_none());
    }
}

#[test]
fn narrow_picker_keeps_close_filter_and_inactive_tab_clickable_after_resize() {
    let theme = Theme::default();
    for mode in [
        PickerMode::Floating,
        PickerMode::Popup(PopupConfig::default()),
    ] {
        let mut state = PickerState::with_mode(mode);
        let mut config = super::tests::cfg(true, false);
        config.filter_label = Some("External");
        for width in [80, 18, 20, 26, 36, 80] {
            let area = Rect::new(4, 3, width, 10);
            for tabs in [None, Some(["Local", "Remote"].as_slice())] {
                config.tabs = tabs;
                let mut buf = Buffer::empty(area);
                let hit = render_picker(&mut buf, area, &theme, &mut state, &[], &config, false, 0);
                let close = hit.close_button;
                assert_eq!(close.width, 3);
                assert_eq!(buf[(close.x, close.y)].symbol(), "[");
                let filter = hit.filter_rect.unwrap();
                assert_eq!(hit.search_bar.right() + 1, filter.x);
                if tabs.is_none() {
                    assert_eq!(filter.right() + 1, close.x);
                    assert_eq!(buf[(filter.right(), filter.y)].symbol(), " ");
                    assert!(filter.width >= 5);
                }
                let remote = tabs.map(|_| hit.tab_rects[1].unwrap());
                state.hit_areas = Some(hit);
                for x in close.x..close.right() {
                    assert!(matches!(
                        handle_picker_input(&click(x, close.y), &mut state, 0, &config),
                        PickerOutcome::Closed
                    ));
                }
                if let Some(tab) = remote {
                    assert!(tab.right() < close.x);
                    assert!(matches!(
                        handle_picker_input(&click(tab.x, tab.y), &mut state, 0, &config),
                        PickerOutcome::TabChanged(1)
                    ));
                }
                assert!(matches!(
                    handle_picker_input(&click(filter.x, filter.y), &mut state, 0, &config),
                    PickerOutcome::FilterCycled
                ));
            }
        }
        let tiny = Rect::new(1, 1, 8, 4);
        let mut buf = Buffer::empty(tiny);
        let hit = render_picker(&mut buf, tiny, &theme, &mut state, &[], &config, false, 0);
        assert!(hit.close_button.is_empty() && state.tab_hit_areas.is_none());
        assert_eq!(buf, Buffer::empty(tiny));
    }
}

#[test]
fn filtered_search_keeps_wide_text_cursor_and_click_gap_on_resize() {
    let theme = Theme::default();
    let mut state = PickerState::with_mode(PickerMode::FullScreen);
    state.set_query("测试");
    state.search_active = true;
    for width in (8..=36).chain((8..36).rev()) {
        let row = Rect::new(2, 1, width, 1);
        let mut buf = Buffer::empty(row);
        let search =
            state.render_search_filter(&mut buf, row, &theme, Some(("Aster Code", "f", true)));
        render_picker_search_bar(
            &mut buf,
            search.x,
            search.y,
            search.width,
            &theme,
            &state,
            true,
            true,
            Some(theme.bg_base),
        );
        let filter = state.filter_area.expect("filter shortcut");
        assert_eq!(search.right() + 1, filter.x);
        assert_eq!(buf[(search.right(), row.y)].symbol(), " ");
        let last = (search.x..search.right())
            .find(|&x| buf[(x, row.y)].symbol() == "试")
            .unwrap_or_else(|| panic!("query invisible at width {width}"));
        assert!(last + 2 < search.right());
        assert_eq!(buf[(last + 2, row.y)].bg, theme.text_primary);
        if width >= 11 {
            assert_eq!(buf[(last - 2, row.y)].symbol(), "测", "width {width}");
        }
        assert_ne!(buf[(filter.x, row.y)].symbol(), "…", "width {width}");
        assert_eq!(buf[(filter.right() - 1, row.y)].symbol(), "f");
    }
}

#[test]
fn terminal_filter_hover_reverses_even_when_only_the_shortcut_fits() {
    let theme = Theme::terminal();
    let mut state = PickerState::with_mode(PickerMode::FullScreen);
    for width in [8, 9, 10, 11, 12, 20, 36] {
        let row = Rect::new(1, 1, width, 1);
        for hovered in [false, true, false] {
            let mut buf = Buffer::empty(row);
            state.filter_hovered = hovered;
            let search =
                state.render_search_filter(&mut buf, row, &theme, Some(("Aster Code", "f", true)));
            let filter = state.filter_area.expect("visible shortcut");
            for col in search.right()..row.right() {
                let reversed = buf[(col, row.y)].modifier.contains(Modifier::REVERSED);
                assert_eq!(
                    reversed,
                    hovered && filter.contains((col, row.y).into()),
                    "{width} {col}"
                );
            }
        }
    }
}

#[test]
fn widening_search_does_not_hide_visible_query_text() {
    let theme = Theme::default();
    for filter in [None, Some(("Local", "f", true))] {
        for query in ["验证", "abc", "long query 123测试"] {
            let mut state = PickerState::with_mode(PickerMode::FullScreen);
            state.set_query(query);
            state.search_active = true;
            let mut previous = String::new();
            for width in 8..=48 {
                let row = Rect::new(2, 1, width, 1);
                let mut buf = Buffer::empty(row);
                let search = state.render_search_filter(&mut buf, row, &theme, filter);
                render_picker_search_bar(
                    &mut buf,
                    search.x,
                    search.y,
                    search.width,
                    &theme,
                    &state,
                    true,
                    true,
                    Some(theme.bg_base),
                );
                let start = search.x + state.search_label(search.width).len() as u16;
                let visible = (start..search.right())
                    .take_while(|&x| buf[(x, row.y)].bg != theme.text_primary)
                    .map(|x| buf[(x, row.y)].symbol())
                    .collect::<String>()
                    .replace(' ', "");
                assert!(
                    visible.ends_with(&previous),
                    "{filter:?} {width}: {previous} -> {visible}"
                );
                previous = visible;
            }
            assert_eq!(previous, query.replace(' ', ""));
        }
    }
}
