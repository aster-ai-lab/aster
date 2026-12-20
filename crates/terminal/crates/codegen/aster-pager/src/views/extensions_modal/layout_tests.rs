use super::*;

#[test]
fn mcp_picker_survives_a_narrow_resize_without_stale_targets() {
    let _theme = crate::theme::cache::pin_theme();
    let mut state = ExtensionsModalState::new(ExtensionsTab::McpServers);
    for (width, height) in [(100, 40), (36, 14), (32, 10), (48, 20), (80, 24)] {
        let area = Rect::new(0, 0, width, height);
        let mut buf = Buffer::empty(area);
        let previous_tab = state.window.active_tab;
        render_extensions_modal(&mut buf, area, &mut state, None, false, 0);
        let rows = buf
            .content()
            .chunks(width as usize)
            .map(|row| row.iter().map(|c| c.symbol()).collect::<String>())
            .collect::<Vec<_>>();
        if width == 32 {
            assert!(rows[height as usize / 2].contains("36x12"));
            assert_eq!(state.window.active_tab, previous_tab);
            assert!(state.window.popup_area.is_none());
            assert!(state.window.close_button_rect.is_none());
            assert!(state.window.shortcut_hits.is_empty());
            assert!(state.window.tab_rects.iter().all(Option::is_none));
            assert!(state.picker_state.hit_areas.is_none());
            assert!(state.picker_state.filter_area.is_none());
            continue;
        }
        assert!(rows.iter().any(|row| row.contains("Loading")), "{rows:?}");
        let close = state.window.close_button_rect.expect("close button");
        assert_eq!(close.intersection(area), close);
        assert!(state.picker_state.hit_areas.is_some());
        assert_eq!(state.active_tab, ExtensionsTab::McpServers);
    }
}

#[test]
fn overlay_preserves_wrapped_tabs_and_has_no_hidden_footer_actions() {
    let _theme = crate::theme::cache::pin_theme();
    let area = Rect::new(0, 0, 36, 16);
    let mut state = ExtensionsModalState::new(ExtensionsTab::McpServers);
    state.pending_action = Some("Refreshing the workspace server configuration".into());
    for label in ["Esc close", "Esc back", "esc back"] {
        match label {
            "Esc back" => state.modal_message = Some(ModalMessage::Error("offline".into())),
            "esc back" => {
                state.modal_message = None;
                state.pending_action = None;
                state.begin_managed_connectors_wait();
            }
            _ => {}
        }
        let mut buf = Buffer::empty(area);
        render_extensions_modal(&mut buf, area, &mut state, None, false, 0);
        let rows = buf
            .content()
            .chunks(area.width as usize)
            .map(|r| r.iter().map(|c| c.symbol()).collect::<String>())
            .collect::<Vec<_>>();
        assert!(rows[2].contains("MCP Servers"), "{rows:?}");
        assert!(rows[3].contains("────"));
        assert!(rows[1..rows.len() - 1].iter().all(|row| row.ends_with('│')));
        if label == "Esc close" {
            assert!(rows.iter().any(|row| row.contains("configuration")));
            assert_eq!(state.window.shortcut_hits.len(), 1);
        }
        let _ = modal_window::footer_tests::click(&buf, &state.window, label);
    }
}

#[test]
fn pending_badge_keeps_the_entry_name_and_right_border() {
    let _theme = crate::theme::cache::pin_theme();
    let mut state = ExtensionsModalState::new(ExtensionsTab::Plugins);
    state.plugins_data = TabDataState::Loaded(aster_hooks_plugins_types::PluginsListResponse {
        plugins: vec![test_plugin_info("review", None)],
    });
    state.pending_entry_index = Some(1);
    for text in [
        "Refreshing the workspace server configuration",
        "正在刷新工作区服务器配置，请稍候",
    ] {
        state.pending_action = Some(text.into());
        for width in [36, 40, 48, 60, 80, 120] {
            let area = Rect::new(0, 0, width, 20);
            let mut buf = Buffer::empty(area);
            render_extensions_modal(&mut buf, area, &mut state, None, false, 0);
            let popup = state.window.popup_area.unwrap();
            let y = (popup.y..popup.bottom())
                .find(|&y| {
                    (popup.x..popup.right())
                        .map(|x| buf[(x, y)].symbol())
                        .collect::<String>()
                        .contains("review")
                })
                .expect("visible plugin name");
            assert_eq!(buf[(popup.right() - 1, y)].symbol(), "│");
            let row = (popup.x..popup.right())
                .map(|x| buf[(x, y)].symbol())
                .collect::<String>()
                .replace(' ', "");
            let full = format!("[{}]", text.replace(' ', ""));
            if width == 120 {
                assert!(row.contains(&full), "{width}: {row}");
            } else {
                let prefix = row
                    .split_once('…')
                    .and_then(|(left, _)| left.split_once('['));
                assert!(
                    row.contains(&full)
                        || prefix
                            .is_some_and(|(_, part)| !part.is_empty()
                                && full.starts_with(&format!("[{part}"))),
                    "{width}: {row}"
                );
            }
        }
    }
}
