use super::*;
use crossterm::event::{KeyModifiers, MouseButton, MouseEvent};

pub(crate) fn click(buf: &Buffer, window: &ModalWindowState, label: &str) -> MouseEvent {
    let hit = window
        .shortcut_hits
        .iter()
        .find(|hit| {
            (hit.rect.x..hit.rect.right())
                .map(|x| buf[(x, hit.rect.y)].symbol())
                .collect::<String>()
                == label
        })
        .unwrap_or_else(|| panic!("missing footer action {label}"));
    assert!(hit.clickable, "{label}");
    MouseEvent {
        kind: MouseEventKind::Down(MouseButton::Left),
        column: hit.rect.right() - 1,
        row: hit.rect.y,
        modifiers: KeyModifiers::NONE,
    }
}

#[test]
fn hints_do_not_highlight_or_dispatch_like_buttons() {
    let area = Rect::new(2, 1, 48, 2);
    let mut buf = Buffer::empty(area);
    let mut window = ModalWindowState::new();
    window.shortcut_hits = render_modal_shortcuts(
        &mut buf,
        area,
        &[
            Shortcut {
                label: "j/k nav",
                clickable: false,
                id: 0,
            },
            Shortcut {
                label: "Esc close",
                clickable: true,
                id: footer_key::ESC,
            },
        ],
        None,
        &Theme::default(),
    );
    let rect = window.shortcut_hits[0].rect;
    let button = click(&buf, &window, "Esc close");
    handle_modal_mouse(
        &mut window,
        MouseEventKind::Moved,
        button.column,
        button.row,
    );
    assert_eq!(window.hovered_shortcut, Some(1));
    handle_modal_mouse(&mut window, MouseEventKind::Moved, rect.x, rect.y);
    assert_eq!(window.hovered_shortcut, None);
    assert!(!matches!(
        handle_modal_mouse(&mut window, button.kind, rect.x, rect.y),
        ModalWindowOutcome::ShortcutActivated(_)
    ));
}

#[test]
fn viewer_chrome_modal_close_has_padding_and_distinct_hover() {
    let mut state = ModalWindowState::new();
    let theme = Theme::default();
    let area = Rect::new(1, 2, 36, 16);
    let mut buf = Buffer::empty(area);
    let config = ModalWindowConfig {
        title: "Review · 设置",
        tabs: None,
        shortcuts: &[],
        sizing: ModalSizing::default(),
        fold_info: None,
    };
    render_modal_window(&mut buf, area, &mut state, &config, &theme).unwrap();
    let close = state.close_button_rect.unwrap();
    for x in close.x..close.right() {
        let cell = buf.cell((x, close.y)).unwrap();
        if x == close.x || x + 1 == close.right() {
            assert_eq!(cell.symbol(), " ");
        } else {
            assert_eq!(cell.fg, theme.text_secondary);
        }
        assert!(matches!(
            handle_modal_mouse(
                &mut state,
                MouseEventKind::Down(MouseButton::Left),
                x,
                close.y
            ),
            ModalWindowOutcome::CloseRequested
        ));
    }
    handle_modal_mouse(&mut state, MouseEventKind::Moved, close.x, close.y);
    render_modal_window(&mut buf, area, &mut state, &config, &theme).unwrap();
    assert!(
        buf.cell((close.x + 2, close.y))
            .unwrap()
            .modifier
            .contains(Modifier::BOLD)
    );
    render_modal_window(
        &mut buf,
        Rect::new(1, 2, 12, 6),
        &mut state,
        &config,
        &theme,
    );
    assert!(!state.close_hovered && state.close_button_rect.is_none());
}

#[test]
fn viewer_chrome_picker_keeps_wide_titles_clear_of_close_button() {
    for width in [10, 18, 20, 26, 36, 48, 80] {
        let area = Rect::new(2, 1, width, 12);
        let mut buf = Buffer::empty(area);
        let theme = Theme::default();
        let frame = crate::views::picker::render_fullscreen_frame(
            &mut buf,
            area,
            &theme,
            Some("应用设置 · Review 目录 / very-long-preview.md"),
            false,
        )
        .unwrap();
        let close = frame.close_button;
        assert_eq!(close.right() + 2, area.right());
        for x in [close.x - 1, close.right()] {
            assert_eq!(buf.cell((x, close.y)).unwrap().symbol(), " ");
        }
        for x in close.x..close.right() {
            assert_eq!(buf.cell((x, close.y)).unwrap().fg, theme.text_secondary);
        }
    }
}

#[test]
fn import_arrows_move_focus_without_changing_selection() {
    use crate::views::import_claude_modal::{
        ImportClaudeModalState, render_import_claude_modal, tests::sample_plan,
    };
    let mut state = ImportClaudeModalState::new(sample_plan(), "/fixture".into());
    let initial = state.focus;
    let selected = state.selected.clone();
    let area = Rect::new(2, 1, 48, 22);
    for label in ["↓", "↑"] {
        let mut buf = Buffer::empty(area);
        render_import_claude_modal(&mut buf, area, &mut state, &Theme::default(), false);
        let mouse = click(&buf, &state.window, label);
        let _ = state.handle_mouse(mouse.kind, mouse.column, mouse.row);
        assert_eq!(state.selected, selected);
        if label == "↓" {
            assert!(state.focus > initial);
        }
    }
    assert_eq!(state.focus, initial);
}
