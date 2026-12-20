//! Frame checks for the borderless follow-up composer.
use super::{AgentPane, AgentView, AppRenderParams, BannerSlotParams, test_fixtures};
use crate::actions::{ActionId, ActionRegistry};
use crate::app::agent::AgentState;
use crate::scrollback::RenderBlock;
use crate::scrollback::blocks::UserPromptBlock;
use crate::scrollback::render::ScratchBuffer;
use crate::theme::Theme;
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
use unicode_width::UnicodeWidthChar;

fn draw(
    agent: &mut AgentView,
    width: u16,
    height: u16,
    compact_preference: bool,
) -> (Buffer, Option<(u16, u16)>) {
    let compact = crate::views::agent::effective_compact(compact_preference, height);
    let mut appearance = agent.scrollback.appearance().clone();
    appearance.prompt.compact = compact;
    appearance.scrollback.keep_prompt_padding_in_compact =
        compact && height > crate::views::agent::SHORT_TERMINAL_ROWS;
    agent.scrollback.set_appearance(appearance);
    agent.prompt.set_compact(compact);

    let area = Rect::new(0, 0, width, height);
    let mut buf = Buffer::empty(area);
    let mut scratch = ScratchBuffer::new();
    let registry = ActionRegistry::defaults();
    let (cursor, _) = agent.draw(
        area,
        &mut buf,
        &registry,
        &mut scratch,
        None,
        false,
        BannerSlotParams::none(),
        false,
        &mut Vec::new(),
        AppRenderParams::default(),
    );
    (buf, cursor)
}

fn row_text(buf: &Buffer, y: u16) -> String {
    (0..buf.area.width)
        .filter_map(|x| buf.cell((x, y)).map(|c| c.symbol().to_string()))
        .collect()
}

#[test]
fn running_turn_uses_the_full_height_and_keeps_one_column_for_each_edge() {
    let _guard = crate::theme::cache::pin_theme();
    let mut agent = test_fixtures::make_agent();
    agent.session.session_id = Some(agent_client_protocol::SessionId::new("running-layout"));
    agent.session.state = AgentState::TurnRunning;
    for (width, height) in [(157, 73), (80, 20), (120, 42)] {
        agent.note_terminal_resize();
        let (buf, _) = draw(&mut agent, width, height, false);
        let panes = &agent.pane_areas;
        let gap = u16::from(height > crate::views::agent::AUTO_COMPACT_MAX_ROWS);
        assert_eq!(panes.scrollback.y, 1 + gap);
        assert!(row_text(&buf, height - 1).contains(":mode"));
        if gap > 0 {
            assert!(row_text(&buf, 1).trim().is_empty());
            assert!(row_text(&buf, panes.prompt.y - 1).trim().is_empty());
        }
        assert_eq!((panes.prompt.x, panes.prompt.right()), (1, width - 1));
        let row = row_text(&buf, panes.prompt.y - 1 - gap);
        assert!(row.contains("[stop]"), "{row:?}");
    }
}

#[test]
fn composer_and_sent_message_use_viewport_margins_in_compact_mode() {
    let _guard = crate::theme::cache::pin_theme();
    let theme = Theme::current();
    let mut agent = test_fixtures::make_agent();
    agent.session.session_id = Some(agent_client_protocol::SessionId::new("viewport-margins"));
    agent.session.state = AgentState::TurnRunning;
    agent
        .scrollback
        .push_block(RenderBlock::UserPrompt(UserPromptBlock::new(
            "Sent message",
        )));

    let mut appearance = agent.scrollback.appearance().clone();
    appearance.scrollback.layout.outer_hpad_left = 4;
    appearance.scrollback.layout.outer_hpad_right = 6;
    agent.scrollback.set_appearance(appearance);

    for (height, preference, left, right) in [
        (42, true, 4, 6),
        (42, false, 4, 6),
        (18, false, 1, 1),
        (42, true, 4, 6),
    ] {
        let width = 120;
        agent.note_terminal_resize();
        let (buf, _) = draw(&mut agent, width, height, preference);
        let prompt = agent.pane_areas.prompt;
        assert_eq!(
            (prompt.x, width - prompt.right()),
            (left, right),
            "{height}"
        );
        let (message_y, _) = (0..height)
            .map(|y| (y, row_text(&buf, y)))
            .find(|(_, row)| row.contains("Sent message"))
            .expect("sent message row");
        for text_y in [agent.prompt.textarea_area().y, message_y] {
            for y in [text_y - 1, text_y + 1] {
                for (x, bg) in [
                    (left - 1, theme.bg_base),
                    (left, theme.bg_light),
                    (width - right - 1, theme.bg_light),
                    (width - right, theme.bg_base),
                ] {
                    let cell = buf.cell((x, y)).expect("message or composer edge");
                    assert_eq!(cell.symbol(), " ", "height {height}, cell ({x}, {y})");
                    assert_eq!(cell.bg, bg, "height {height}, cell ({x}, {y})");
                }
            }
        }
    }
}

#[test]
fn followup_composer_pads_arrow_inside_fill_with_status_on_page() {
    let _guard = crate::theme::cache::pin_theme();
    let theme = Theme::current();
    let mut agent = test_fixtures::make_agent();
    // Session-bound so the follow-up composer (not welcome) paints.
    agent.session.session_id = Some(agent_client_protocol::SessionId::new("composer-layout"));
    agent.session.models.current = Some(agent_client_protocol::ModelId::new("kimi/K3.1 Pro"));
    agent.session.yolo_mode = true;

    let (buf, _) = draw(&mut agent, 100, 36, false);
    let ta = agent.prompt.textarea_area();
    assert!(
        ta.width > 0 && ta.height >= 1,
        "composer textarea must be laid out, got {ta:?}"
    );

    let prompt = agent.pane_areas.prompt;
    let draft_y = ta.y;
    assert_eq!(draft_y, prompt.y + 1, "one blank row above the draft");
    let draft = row_text(&buf, draft_y);
    let lead = crate::glyphs::composer_lead_arrow()
        .chars()
        .next()
        .unwrap_or('\u{2192}');
    assert!(
        draft.contains("Add a follow-up"),
        "placeholder on the elevated draft row, got {draft:?} y={draft_y}"
    );
    assert!(
        draft.contains(lead),
        "Cursor-like → lead arrow must be present on the left, got {draft:?}"
    );
    assert!(
        !draft.contains('❯'),
        "left ❯ must not appear on the Cursor-like bar, got {draft:?}"
    );
    assert!(
        !draft.contains('\u{2191}'),
        "right ↑ submit chip must not appear, got {draft:?}"
    );
    let lead_at = draft.find(lead).expect("lead");
    let ph_at = draft.find("Add a follow-up").expect("placeholder");
    assert!(
        lead_at < ph_at,
        "→ must sit to the left of the placeholder, got {draft:?}"
    );
    assert_eq!(
        buf.cell((ta.x, draft_y)).map(|c| c.bg),
        Some(theme.bg_light),
        "draft row must be elevated fill"
    );
    let bottom_pad_y = draft_y + ta.height;
    for y in [prompt.y, bottom_pad_y] {
        for x in prompt.x..prompt.right() {
            let cell = buf.cell((x, y)).expect("padding cell");
            assert_eq!(cell.symbol(), " ", "padding at ({x}, {y})");
            assert_eq!(cell.bg, theme.bg_light, "padding fill at ({x}, {y})");
        }
    }
    let status_y = bottom_pad_y + 1;
    let status = row_text(&buf, status_y);
    assert!(
        status.contains("kimi") || status.contains("K3.1") || status.contains("yolo"),
        "model/mode status under the bar, got {status:?} y={status_y}"
    );
    assert_eq!(
        buf.cell((ta.x, status_y)).map(|c| c.bg),
        Some(theme.bg_base),
        "status must sit on the page canvas immediately under the fill"
    );
    assert!(
        !status.contains('\u{2500}')
            && !status.contains('\u{256d}')
            && !status.contains('\u{2570}'),
        "no box border glyphs around the Cursor-like composer, got {status:?}"
    );
    let last_row = row_text(&buf, buf.area.height - 1);
    assert!(
        last_row.contains("Shift+Tab") && last_row.contains("shortcuts"),
        "the final terminal row paints shortcuts, got {last_row:?}"
    );
}

#[test]
fn running_composer_keeps_placeholder_caret_and_chinese_draft_on_resize() {
    let _guard = crate::theme::cache::pin_theme();
    let theme = Theme::current();
    let mut agent = test_fixtures::make_agent();
    agent.session.session_id = Some(agent_client_protocol::SessionId::new("running-composer"));
    agent.session.state = AgentState::TurnRunning;

    let sizes = [
        (140, 42, 1),
        (68, 18, 1),
        (68, 17, 1),
        (68, 16, 0),
        (68, 14, 0),
        (140, 42, 1),
    ];
    for (width, height, pad) in sizes {
        agent.note_terminal_resize();
        let (buf, cursor) = draw(&mut agent, width, height, false);
        let prompt = agent.pane_areas.prompt;
        let (x, y) = cursor.expect("focused composer caret");
        assert!(y > 0 && y + 1 < height, "{width}: caret at row {y}");
        assert_eq!(y, prompt.y + pad, "{width}×{height}");
        assert_eq!(agent.prompt.textarea_area().height, 1, "{width}×{height}");
        let status_y = y + 1 + pad;
        assert_eq!(status_y + 1, prompt.bottom(), "{width}×{height}");
        let draft = row_text(&buf, y);
        assert!(draft.contains("Queue a follow-up"), "{width}: {draft:?}");
        let caret = buf.cell((x, y)).expect("caret cell");
        assert_eq!(caret.symbol(), " ", "{width}: caret overlaps placeholder");
        assert_eq!(caret.bg, theme.bg_light, "{width}: caret fill");
        assert_eq!(
            buf.cell((x + 1, y)).expect("placeholder cell").symbol(),
            "Q"
        );
        for row in y - 1..=y + 1 {
            assert!(!row_text(&buf, row).contains('▀'), "{width}: halo at {row}");
        }
        for row in (prompt.y..status_y).filter(|&row| row != y) {
            for col in prompt.x..prompt.right() {
                let cell = buf.cell((col, row)).expect("padding cell");
                assert_eq!(cell.symbol(), " ", "padding at ({col}, {row})");
                assert_eq!(cell.bg, theme.bg_light, "padding fill at ({col}, {row})");
            }
        }
        assert_eq!(
            buf.cell((x, status_y)).expect("status row").bg,
            theme.bg_base
        );

        agent.active_pane = AgentPane::Scrollback;
        let (buf, cursor) = draw(&mut agent, width, height, false);
        assert_eq!(cursor, None, "scrollback has focus at {width}×{height}");
        assert_eq!(agent.pane_areas.prompt, prompt, "{width}×{height}");
        let ta = agent.prompt.textarea_area();
        assert_eq!((ta.y, ta.height), (y, 1), "{width}×{height}");
        let row = row_text(&buf, y);
        assert!(
            row.contains("Queue a follow-up") && row.contains("Enter: queue"),
            "{row}"
        );
        assert_eq!(
            buf.cell((x, status_y)).expect("status row").bg,
            theme.bg_base
        );
        agent.active_pane = AgentPane::Prompt;
    }

    let draft = "/goal 繼續完成\n保留第二行";
    agent.prompt.set_text(draft);
    agent.prompt.set_cursor(draft.len());
    let registry = ActionRegistry::defaults();
    let interject = registry
        .find(ActionId::InterjectPrompt)
        .expect("send-now action");
    assert_eq!(
        agent
            .current_shortcut_hints(&registry)
            .iter()
            .filter(|hint| hint.label == interject.label)
            .count(),
        1,
        "the running composer should advertise send-now once"
    );
    for (width, height, pad) in sizes {
        agent.note_terminal_resize();
        let (buf, cursor) = draw(&mut agent, width, height, false);
        let ta = agent.prompt.textarea_area();
        assert_eq!(agent.prompt.text(), draft);
        assert_eq!(ta.y, agent.pane_areas.prompt.y + pad, "{width}×{height}");
        assert_eq!(ta.height, 2, "{width}×{height}");
        for y in [ta.y.saturating_sub(pad), ta.bottom() + pad - 1] {
            assert_eq!(buf.cell((ta.x, y)).expect("draft band").bg, theme.bg_light);
        }
        let mut expected_caret = (ta.x, ta.y);
        for (index, row) in draft.lines().enumerate() {
            let row_y = ta.y + index as u16;
            let mut col = ta.x;
            for character in row.chars() {
                let cell = buf.cell((col, row_y)).expect("draft cell");
                assert_eq!(
                    cell.symbol(),
                    character.to_string(),
                    "{width}: column {col}"
                );
                assert_eq!(cell.bg, theme.bg_light, "{width}: draft fill at {col}");
                col += character.width().expect("printable draft text") as u16;
            }
            expected_caret = (col, row_y);
        }
        assert_eq!(
            cursor,
            Some(expected_caret),
            "{width}×{height}: draft caret"
        );
    }
}

#[test]
fn caption_clicks_open_model_usage_and_permission_controls() {
    use crate::app::actions::Action;
    use crate::app::app_view::InputOutcome;
    use crate::views::modal::ActiveModal;
    use crossterm::event::{Event, KeyModifiers, MouseButton, MouseEvent, MouseEventKind};

    let _guard = crate::theme::cache::pin_theme();
    let mut agent = test_fixtures::make_agent();
    agent.session.session_id = Some(agent_client_protocol::SessionId::new("caption"));
    let id = agent_client_protocol::ModelId::new("mock/gpt");
    agent.session.models.current = Some(id.clone());
    agent.session.models.available.insert(
        id.clone(),
        agent_client_protocol::ModelInfo::new(id, "Mock GPT".to_owned()),
    );
    agent.session.yolo_mode = true;
    let (buf, _) = draw(&mut agent, 100, 36, false);
    let row = agent.pane_areas.prompt.bottom() - 1;
    let text = row_text(&buf, row);
    let registry = ActionRegistry::defaults();
    let mut click = |label: &str| {
        let prefix = text
            .split_once(label)
            .unwrap_or_else(|| panic!("{label} in {text:?}"))
            .0;
        let column = unicode_width::UnicodeWidthStr::width(prefix) as u16;
        assert!(agent.on_click_target(column, row), "{label} in {text:?}");
        agent.handle_input(
            &Event::Mouse(MouseEvent {
                kind: MouseEventKind::Down(MouseButton::Left),
                column,
                row,
                modifiers: KeyModifiers::NONE,
            }),
            &registry,
        )
    };
    assert!(matches!(
        click("YOLO"),
        InputOutcome::Action(Action::OpenSettingsFocus {
            key: "permission_mode"
        })
    ));
    assert!(matches!(
        click("Σ"),
        InputOutcome::Action(Action::ShowUsage)
    ));
    click("Mock GPT");
    assert!(
        matches!(agent.active_modal, Some(ActiveModal::ArgPicker { ref command, .. }) if command == "model")
    );
    assert!(agent.session.is_yolo());
}

#[test]
fn one_click_toggles_read_summary_and_expands_command_preview() {
    use crate::scrollback::types::DisplayMode;
    use crossterm::event::{MouseButton, MouseEvent, MouseEventKind};
    let _guard = crate::theme::cache::pin_theme();
    crate::appearance::cache::set_group_tool_verbs(true);
    let mut agent = test_fixtures::make_agent();
    agent.session.session_id = Some(agent_client_protocol::SessionId::new("tools"));
    agent
        .scrollback
        .push_block(RenderBlock::read("Cargo.toml", None));
    agent
        .scrollback
        .push_block(RenderBlock::read("README.md", None));
    let command = agent
        .scrollback
        .push_block(RenderBlock::execute_with_output(
            "test",
            "one\ntwo\nthree\n",
            None::<String>,
        ));
    let click = |agent: &mut AgentView, label: &str| {
        let (buf, _) = draw(agent, 110, 38, false);
        let (column, row) = (0..38)
            .find_map(|y| {
                let text = row_text(&buf, y);
                let prefix = text.split_once(label)?.0;
                Some((unicode_width::UnicodeWidthStr::width(prefix) as u16, y))
            })
            .unwrap_or_else(|| panic!("missing {label} in {buf:?}"));
        assert!(agent.on_click_target(column, row), "{label}");
        for kind in [
            MouseEventKind::Down(MouseButton::Left),
            MouseEventKind::Up(MouseButton::Left),
        ] {
            agent.handle_mouse(&MouseEvent {
                kind,
                column,
                row,
                modifiers: crossterm::event::KeyModifiers::NONE,
            });
        }
    };
    click(&mut agent, "Read 2 files");
    assert!(agent.scrollback.get_cached_entry_layouts().unwrap()[0].is_expanded_verb_header());
    click(&mut agent, "Read 2 files");
    assert!(!agent.scrollback.get_cached_entry_layouts().unwrap()[0].is_expanded_verb_header());
    click(&mut agent, "more lines");
    assert_eq!(
        agent.scrollback.get_by_id(command).unwrap().display_mode,
        DisplayMode::Expanded
    );
}
