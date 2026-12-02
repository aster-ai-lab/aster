//! Frame checks for the borderless follow-up composer.
use super::{AgentView, AppRenderParams, BannerSlotParams, test_fixtures};
use crate::actions::{ActionId, ActionRegistry};
use crate::app::agent::AgentState;
use crate::scrollback::render::ScratchBuffer;
use crate::theme::Theme;
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;

fn draw(agent: &mut AgentView, width: u16, height: u16) -> (Buffer, Option<(u16, u16)>) {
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
fn followup_composer_pads_arrow_inside_fill_with_status_on_page() {
    let _guard = crate::theme::cache::pin_theme();
    let theme = Theme::current();
    let mut agent = test_fixtures::make_agent();
    // Session-bound so the follow-up composer (not welcome) paints.
    agent.session.session_id = Some(agent_client_protocol::SessionId::new("composer-layout"));
    agent.session.models.current = Some(agent_client_protocol::ModelId::new("kimi/K3.1 Pro"));
    agent.session.yolo_mode = true;

    let (buf, _) = draw(&mut agent, 100, 36);
    let ta = agent.prompt.textarea_area();
    assert!(
        ta.width > 0 && ta.height >= 1,
        "composer textarea must be laid out, got {ta:?}"
    );

    let draft_y = ta.y;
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
    let status_y = draft_y + ta.height;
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
    assert!(draft_y > 0);
    let above_draft = row_text(&buf, draft_y - 1);
    assert!(
        [&above_draft, &draft, &status]
            .iter()
            .all(|row| !row.contains('▀')),
        "the draft and neighboring rows must not contain a half-block halo"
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

    let sizes = [(96, 24), (68, 18), (96, 24)];
    for (width, height) in sizes {
        agent.note_terminal_resize();
        let (buf, cursor) = draw(&mut agent, width, height);
        let (x, y) = cursor.expect("focused composer caret");
        assert!(y > 0 && y + 1 < height, "{width}: caret at row {y}");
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
    }

    let draft = "继续验收中文";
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
    for (width, height) in sizes {
        agent.note_terminal_resize();
        let (buf, cursor) = draw(&mut agent, width, height);
        let ta = agent.prompt.textarea_area();
        assert_eq!(agent.prompt.text(), draft);
        for (index, character) in draft.chars().enumerate() {
            let col = ta.x + index as u16 * 2;
            let cell = buf.cell((col, ta.y)).expect("draft cell");
            assert_eq!(
                cell.symbol(),
                character.to_string(),
                "{width}: column {col}"
            );
            assert_eq!(cell.bg, theme.bg_light, "{width}: draft fill at {col}");
        }
        assert_eq!(cursor, Some((ta.x + 12, ta.y)), "{width}: draft caret");
    }
}
