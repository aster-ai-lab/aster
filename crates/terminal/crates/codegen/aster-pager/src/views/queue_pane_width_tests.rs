use super::*;

#[test]
fn wide_queue_text_does_not_hide_the_first_action_in_terminal_output() {
    for width in 32..=55 {
        for can_send in [true, false] {
            let mut pane = QueuePane::new();
            let local = std::collections::VecDeque::from([QueuedPrompt::plain(
                1,
                "第一条：重新核实表格与列表。第二条：检查历史滚动。",
                QueueEntryKind::Prompt,
            )]);
            pane.sync_from_merged(&local, &[], None, None, &Default::default());
            pane.list_state.select_by_id(1);
            let area = Rect::new(0, 0, width, 1);
            let blank = Buffer::empty(area);
            let mut buf = blank.clone();
            pane.render(
                area,
                &mut buf,
                true,
                &LayoutConfig::default(),
                None,
                can_send,
            );
            // Buffer::diff skips the trailing cell of each wide glyph.
            let output = blank.diff(&buf);
            let rect = if can_send {
                pane.send_now.rect
            } else {
                pane.edit_button.rect
            }
            .expect("action");
            assert!(
                output
                    .iter()
                    .any(|(x, y, cell)| (*x, *y) == (rect.x, rect.y) && cell.symbol() == "["),
                "width {width}, send {can_send}"
            );
        }
    }
}

#[test]
fn action_gutters_are_blank_and_do_not_dispatch_even_over_wide_text() {
    let mut pane = QueuePane::new();
    let local = std::collections::VecDeque::from([QueuedPrompt::plain(
        42,
        "核对表格的宽度和行距，以及每条消息的按钮是否都能被正确点击。".repeat(4),
        QueueEntryKind::Prompt,
    )]);
    pane.sync_from_merged(&local, &[], None, None, &Default::default());
    pane.list_state.select_by_id(42);
    for width in 38..=120 {
        for can_send in [false, true] {
            let area = Rect::new(3, 2, width, 1);
            let blank = Buffer::empty(area);
            let mut buf = blank.clone();
            pane.render(
                area,
                &mut buf,
                true,
                &LayoutConfig::default(),
                None,
                can_send,
            );
            let buttons = [
                pane.send_now.rect,
                pane.edit_button.rect,
                pane.delete_button.rect,
            ];
            assert_eq!(buttons[0].is_some(), can_send);
            assert!(buttons[1].is_some() && buttons[2].is_some());
            let output = blank.diff(&buf);
            for (i, button) in buttons.iter().enumerate() {
                let Some(rect) = button else { continue };
                let x = rect.x - 1;
                assert_eq!(buf[(x, rect.y)].symbol(), " ", "{width} {i}");
                assert!(buf[(x - 1, rect.y)].symbol().width() <= 1);
                for col in x..rect.right() {
                    let hits = [
                        pane.send_now_click(col, rect.y),
                        pane.edit_click(col, rect.y),
                        pane.delete_click(col, rect.y),
                    ];
                    for (j, hit) in hits.iter().enumerate() {
                        assert_eq!(*hit, (col > x && i == j).then_some(42), "{width} {i} {col}");
                    }
                    if col > x {
                        assert!(output.iter().any(|(cx, cy, _)| (*cx, *cy) == (col, rect.y)));
                    }
                }
            }
        }
    }
}

#[test]
fn empty_queue_drops_last_rendered_action_targets() {
    let mut pane = QueuePane::new();
    let local = std::collections::VecDeque::from([QueuedPrompt::plain(
        42,
        "hello",
        QueueEntryKind::Prompt,
    )]);
    pane.sync_from_merged(&local, &[], None, None, &Default::default());
    pane.list_state.select_by_id(42);
    let area = Rect::new(0, 0, 60, 1);
    let mut buf = Buffer::empty(area);
    pane.render(area, &mut buf, true, &LayoutConfig::default(), None, true);
    let actions = [
        pane.send_now.rect,
        pane.edit_button.rect,
        pane.delete_button.rect,
    ];
    pane.sync_from_merged(&Default::default(), &[], None, None, &Default::default());
    pane.render(area, &mut buf, true, &LayoutConfig::default(), None, true);
    for action in actions {
        let rect = action.expect("previous frame");
        assert_eq!(pane.send_now_click(rect.x, rect.y), None);
        assert_eq!(pane.edit_click(rect.x, rect.y), None);
        assert_eq!(pane.delete_click(rect.x, rect.y), None);
    }
}

#[test]
fn queue_reserves_text_before_actions_across_resize_and_hover() {
    let mut pane = QueuePane::new();
    let message = "AA 重新核实表格与列表。".repeat(12);
    let local = std::collections::VecDeque::from([
        QueuedPrompt::plain(41, message.clone(), QueueEntryKind::Prompt),
        QueuedPrompt::plain(42, format!("{message}\nnext\nlast"), QueueEntryKind::Prompt),
    ]);
    pane.sync_from_merged(&local, &[], None, None, &Default::default());
    pane.list_state.select_by_id(41);
    for width in [78, 34, 118, 46, 78] {
        for hover in [None, Some(42), None] {
            pane.hovered_row_id = hover;
            let area = Rect::new(1, 1, width, 2);
            let mut buf = Buffer::empty(area);
            pane.render(area, &mut buf, true, &LayoutConfig::default(), None, true);
            let send = pane.send_now.rect.expect("send action");
            let y = if hover.is_some() { 2 } else { 1 };
            assert_eq!(send.y, y);
            let row = |y, end| {
                let mut text = String::new();
                let mut x = area.x;
                while x < end {
                    let symbol = buf[(x, y)].symbol();
                    text.push_str(symbol);
                    x += symbol.width().max(1) as u16;
                }
                text
            };
            let text = row(y, send.x);
            assert!(text.contains("AA") && text.contains('…'), "{width}: {text}");
            assert!(text.ends_with(' '));
            if hover.is_some() && width >= 46 {
                assert!(text.trim_end().ends_with("(+2 lines)"), "{text}");
            }
            let other = row(3 - y, area.right());
            assert!(
                other.contains("重新核实") && other.contains('…'),
                "{width}: {other}"
            );
            assert_eq!(
                pane.entries.first().expect("first row").copy_text(),
                message
            );
        }
    }
}

#[test]
fn narrow_queue_never_splits_a_suffix_or_bash_prefix() {
    for kind in [
        QueueEntryKind::Command,
        QueueEntryKind::BashCommand,
        QueueEntryKind::Prompt,
    ] {
        let prompt = QueuedPrompt::plain(42, "abcdef0123456789\nsecond", kind);
        let mut pane = QueuePane::new();
        pane.sync_from_merged(
            &std::collections::VecDeque::from([prompt]),
            &[],
            None,
            None,
            &Default::default(),
        );
        let entry = pane.entries.first_mut().expect("queued");
        for width in 0..=32 {
            entry.rebuild_styled_for_width(width);
            let line = entry.content().to_string();
            assert!(line.width() <= usize::from(width), "{width}: {line}");
            if width >= 6 {
                assert!(line.contains("abc"), "{width}: {line}");
            }
            if line.contains('(') {
                assert!(line.ends_with("(+1 line)"));
            }
        }
    }
}

#[test]
fn narrow_actions_target_only_the_displayed_row_after_resize() {
    let mut pane = QueuePane::new();
    let local = std::collections::VecDeque::from([
        QueuedPrompt::plain(41, "第一条", QueueEntryKind::Prompt),
        QueuedPrompt::plain(42, "第二条", QueueEntryKind::Prompt),
    ]);
    pane.sync_from_merged(&local, &[], None, None, &Default::default());
    pane.list_state.select_by_id(41);
    for width in (14..=44).rev() {
        let area = Rect::new(2, 3, width, 2);
        for (hover, id) in [(Some(42), 42), (None, 41)] {
            pane.hovered_row_id = hover;
            let mut buf = Buffer::empty(area);
            pane.render(area, &mut buf, true, &LayoutConfig::default(), None, true);
            let send = pane.send_now.rect.expect("send");
            let edit = pane.edit_button.rect.expect("edit");
            let cancel = pane.delete_button.rect.expect("cancel");
            let row: String = (area.x..area.right())
                .map(|x| buf[(x, send.y)].symbol())
                .collect();
            assert!(
                row.contains(if id == 42 { "#2" } else { "#1" }),
                "{width}: {row}"
            );
            for (rect, expected) in [
                (send, [Some(id), None, None]),
                (edit, [None, Some(id), None]),
                (cancel, [None, None, Some(id)]),
            ] {
                assert_eq!(buf[(rect.x, rect.y)].symbol(), "[");
                assert_eq!(buf[(rect.right() - 1, rect.y)].symbol(), "]");
                for x in rect.x..rect.right() {
                    assert_eq!(
                        [
                            pane.send_now_click(x, rect.y),
                            pane.edit_click(x, rect.y),
                            pane.delete_click(x, rect.y)
                        ],
                        expected
                    );
                }
            }
        }
    }
}
