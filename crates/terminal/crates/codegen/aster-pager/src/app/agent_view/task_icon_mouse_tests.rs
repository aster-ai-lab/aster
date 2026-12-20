//! Full-pipeline mouse tests for the per-task action icons: `[↗]` (view) and
//! `[✗]` (Tasks pane kill) / `[stop]` (dock kill).
//!
//! Unlike `dock_input_tests`, nothing forges `pane_areas`: every test paints a
//! real frame with `draw`, locates the icon cells the frame actually painted,
//! and drives hover and click through `handle_mouse` at those exact cells. This
//! is the paint-vs-hit-test agreement the user exercises.
use super::test_fixtures::make_agent;
use super::{AgentView, BannerSlotParams};
use crate::actions::ActionRegistry;
use crate::app::actions::Action;
use crate::app::app_view::InputOutcome;
use crate::scrollback::render::ScratchBuffer;
use crate::views::tasks_pane::TaskEntryId;
use crossterm::event::{Event, KeyModifiers, MouseButton, MouseEvent, MouseEventKind};
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;
fn cell_symbol(buf: &Buffer, x: u16, y: u16) -> String {
    buf.cell((x, y))
        .map(|c| c.symbol().to_string())
        .unwrap_or_else(|| panic!("missing cell at ({x},{y})"))
}
fn mouse(kind: MouseEventKind, column: u16, row: u16) -> MouseEvent {
    MouseEvent {
        kind,
        column,
        row,
        modifiers: KeyModifiers::NONE,
    }
}
fn draw_frame(agent: &mut AgentView, area: Rect) -> Buffer {
    let mut buf = Buffer::empty(area);
    let mut scratch = ScratchBuffer::new();
    let _ = agent.draw(
        area,
        &mut buf,
        &ActionRegistry::defaults(),
        &mut scratch,
        None,
        false,
        BannerSlotParams::none(),
        false,
        &mut Vec::new(),
        super::AppRenderParams::default(),
    );
    buf
}
/// All cells whose symbol matches `sym` exactly, in reading order.
fn find_symbol(buf: &Buffer, sym: &str) -> Vec<(u16, u16)> {
    let area = *buf.area();
    let mut hits = Vec::new();
    for y in area.y..area.bottom() {
        for x in area.x..area.right() {
            if buf.cell((x, y)).is_some_and(|c| c.symbol() == sym) {
                hits.push((x, y));
            }
        }
    }
    hits
}
fn insert_running_task(agent: &mut AgentView, task_id: &str) {
    let entry_id = agent
        .scrollback
        .push_block(crate::scrollback::block::RenderBlock::BgTask(
            crate::scrollback::blocks::BgTaskBlock::started("sleep 5", task_id),
        ));
    insert_running_task_with_entry(agent, task_id, Some(entry_id));
}
fn insert_running_task_with_entry(
    agent: &mut AgentView,
    task_id: &str,
    scrollback_entry_id: Option<crate::scrollback::entry::EntryId>,
) {
    agent.session.bg_tasks.insert(
        task_id.into(),
        crate::app::agent::BgTaskState {
            task_id: task_id.into(),
            tool_call_id: format!("call-{task_id}"),
            command: "sleep 5".into(),
            description: None,
            cwd: "/tmp".into(),
            output_file: "/tmp/out".into(),
            status: crate::app::agent::BgTaskStatus::Running,
            start_time: std::time::SystemTime::now(),
            end_time: None,
            exit_code: None,
            signal: None,
            stdout: String::new(),
            stdout_line_count: 0,
            truncated: false,
            pending_kill: false,
            kill_requested_at: None,
            scrollback_entry_id,
            is_monitor: false,
            restored_from_replay: false,
        },
    );
}
#[test]
fn short_tasks_pane_keeps_the_first_task_actionable_below_its_header() {
    crate::views::dock::set_enabled_for_test(false);
    let mut agent = make_agent();
    insert_running_task(&mut agent, "bg-1");
    for height in [14, 13, 12] {
        let area = Rect::new(0, 0, 32, height);
        let _ = draw_frame(&mut agent, area);
        let buf = draw_frame(&mut agent, area);
        let rows = buf
            .content()
            .chunks(32)
            .map(|row| row.iter().map(|cell| cell.symbol()).collect::<String>())
            .collect::<Vec<_>>();
        let header = rows.iter().position(|row| row.contains("Tasks 1")).unwrap();
        let (x, y) = find_symbol(&buf, "✗")
            .into_iter()
            .find(|&(_, y)| usize::from(y) > header)
            .unwrap_or_else(|| panic!("missing task action at {height} rows: {rows:?}"));
        assert_eq!(usize::from(y), header + 1);
        assert!(rows[header + 1].contains("sleep 5"));
        assert!(rows.iter().any(|row| row.contains("Task started")));
        assert!(rows.iter().any(|row| row.contains("Add a follow-up")));
        if height != 12 {
            continue;
        }
        let result = agent.handle_mouse(&mouse(MouseEventKind::Down(MouseButton::Left), x, y));
        assert!(matches!(result, InputOutcome::Action(Action::KillBgTask(id)) if id == "bg-1"));
    }
}

/// Tasks pane (dock off): the frame paints `[↗]` and `[✗]` on a running task
/// row; hovering each icon activates it and clicking fires its action.
#[test]
fn tasks_pane_icons_hover_and_click_where_painted() {
    let mut agent = make_agent();
    insert_running_task(&mut agent, "bg-1");
    let area = Rect::new(0, 0, 80, 30);
    let _ = draw_frame(&mut agent, area);
    let buf = draw_frame(&mut agent, area);
    let kill = *find_symbol(&buf, "\u{2717}")
        .first()
        .expect("kill icon [✗] painted for a running task");
    let view = *find_symbol(&buf, "\u{2197}")
        .first()
        .expect("view icon [↗] painted for a running task");
    let _ = agent.handle_mouse(&mouse(MouseEventKind::Moved, kill.0, kill.1));
    assert_eq!(
        agent.tasks.hovered_kill,
        Some(TaskEntryId::BgTask("bg-1".into())),
        "hovering the painted [✗] must activate it"
    );
    let outcome = agent.handle_mouse(&mouse(
        MouseEventKind::Down(MouseButton::Left),
        kill.0,
        kill.1,
    ));
    assert!(
        matches!(outcome, InputOutcome::Action(Action::KillBgTask(ref id)) if id == "bg-1"),
        "clicking the painted [✗] must kill the task, got {outcome:?}"
    );
    let _ = agent.handle_mouse(&mouse(MouseEventKind::Moved, view.0, view.1));
    assert_eq!(
        agent.tasks.hovered_view,
        Some(TaskEntryId::BgTask("bg-1".into())),
        "hovering the painted [↗] must activate it"
    );
    let outcome = agent.handle_mouse(&mouse(
        MouseEventKind::Down(MouseButton::Left),
        view.0,
        view.1,
    ));
    assert!(
        matches!(outcome, InputOutcome::Changed),
        "clicking the painted [↗] must open the viewer, got {outcome:?}"
    );
    assert!(
        agent.block_viewer.is_some(),
        "the [↗] click must open the bg task viewer"
    );
}
/// A task whose scrollback entry never materialized (completed-early race) or
/// dangles after a scrollback swap must still open its viewer from `[↗]`: the
/// task state carries the stdout, and the dock path already opens it.
#[test]
fn tasks_pane_view_click_opens_viewer_without_scrollback_entry() {
    let mut agent = make_agent();
    insert_running_task_with_entry(&mut agent, "bg-1", None);
    let area = Rect::new(0, 0, 80, 30);
    let _ = draw_frame(&mut agent, area);
    let buf = draw_frame(&mut agent, area);
    let view = *find_symbol(&buf, "\u{2197}")
        .first()
        .expect("view icon [↗] painted for a running task");
    let _ = agent.handle_mouse(&mouse(MouseEventKind::Moved, view.0, view.1));
    let outcome = agent.handle_mouse(&mouse(
        MouseEventKind::Down(MouseButton::Left),
        view.0,
        view.1,
    ));
    assert!(
        matches!(outcome, InputOutcome::Changed),
        "clicking the painted [↗] must open the viewer, got {outcome:?}"
    );
    assert!(
        agent.block_viewer.is_some(),
        "the [↗] click must open the bg task viewer even without a scrollback entry"
    );
    let buf = draw_frame(&mut agent, area);
    assert!(
        agent.block_viewer.is_some(),
        "the viewer must stay open across a repaint without a scrollback entry"
    );
    let painted: String = (0..area.height)
        .map(|y| {
            (0..area.width)
                .map(|x| cell_symbol(&buf, x, y))
                .collect::<Vec<_>>()
                .concat()
        })
        .collect::<Vec<_>>()
        .join("\n");
    assert!(
        painted.contains("sleep 5"),
        "the viewer header must show the task command: {painted}"
    );
}
fn insert_running_subagent(agent: &mut AgentView, child_session_id: &str) {
    let info = super::test_fixtures::running_subagent_info(child_session_id);
    agent
        .subagent_sessions
        .insert(child_session_id.to_string(), info);
    agent.insert_test_child(
        child_session_id.to_string(),
        Box::new(super::test_fixtures::make_agent()),
    );
}
/// Dock subagent row: hovering reveals `[↗][stop]`; the painted `[stop]` must
/// kill the subagent and the painted `[↗]` must open it fullscreen.
#[test]
fn dock_subagent_icons_hover_and_click_where_painted() {
    crate::views::dock::set_enabled_for_test(true);
    let mut agent = make_agent();
    insert_running_subagent(&mut agent, "child-1");
    let area = Rect::new(0, 0, 80, 30);
    let buf = draw_frame(&mut agent, area);
    assert!(agent.dock_on, "dock must be on for this test");
    let dock = agent.pane_areas.dock;
    assert!(dock.height >= 2, "dock painted: {dock:?}");
    let row_y = dock.y + 1;
    let row: String = (0..area.width)
        .map(|x| cell_symbol(&buf, x, row_y))
        .collect::<Vec<_>>()
        .concat();
    assert!(
        row.contains("Subagent test"),
        "subagent row painted: {row:?}"
    );
    let _ = agent.handle_mouse(&mouse(MouseEventKind::Moved, dock.x + 5, row_y));
    let buf = draw_frame(&mut agent, area);
    let row: String = (0..area.width)
        .map(|x| cell_symbol(&buf, x, row_y))
        .collect::<Vec<_>>()
        .concat();
    assert!(
        row.contains('\u{2197}') && row.contains("[stop]"),
        "hovered dock subagent row must show [↗][stop]: {row:?}"
    );
    let view_x = (0..area.width)
        .find(|x| cell_symbol(&buf, *x, row_y) == "\u{2197}")
        .expect("[↗] painted on hovered subagent row");
    let kill_x = (0..area.width)
        .rev()
        .find(|x| cell_symbol(&buf, *x, row_y) == "s")
        .expect("[stop] painted on hovered subagent row");
    let _ = agent.handle_mouse(&mouse(MouseEventKind::Moved, kill_x, row_y));
    let _ = draw_frame(&mut agent, area);
    let outcome = agent.handle_mouse(&mouse(
        MouseEventKind::Down(MouseButton::Left),
        kill_x,
        row_y,
    ));
    assert!(
        matches!(outcome, InputOutcome::Action(Action::KillSubagent(ref id)) if id == "sa-child-1"),
        "clicking the painted [stop] must kill the subagent, got {outcome:?}"
    );
    let _ = agent.handle_mouse(&mouse(MouseEventKind::Moved, view_x, row_y));
    let _ = draw_frame(&mut agent, area);
    let outcome = agent.handle_mouse(&mouse(
        MouseEventKind::Down(MouseButton::Left),
        view_x,
        row_y,
    ));
    assert!(
        matches!(outcome, InputOutcome::Changed),
        "clicking the painted [↗] must open the subagent, got {outcome:?}"
    );
    assert_eq!(
        agent.active_subagent.as_deref(),
        Some("child-1"),
        "the [↗] click must open the subagent fullscreen"
    );
}
/// Dock (remote `dock_enabled`): hovering a task row reveals `[↗][stop]`;
/// hovering and clicking the painted icons must act on that row.
#[test]
fn dock_icons_hover_and_click_where_painted() {
    crate::views::dock::set_enabled_for_test(true);
    let mut agent = make_agent();
    insert_running_task(&mut agent, "bg-1");
    let area = Rect::new(0, 0, 80, 30);
    let buf = draw_frame(&mut agent, area);
    assert!(agent.dock_on, "dock must be on for this test");
    let dock = agent.pane_areas.dock;
    let row_y = (dock.y..dock.bottom())
        .find(|y| {
            let text: String = (0..area.width)
                .map(|x| cell_symbol(&buf, x, *y))
                .collect::<Vec<_>>()
                .concat();
            text.contains("sleep 5")
        })
        .expect("dock task row painted");
    let _ = agent.handle_mouse(&mouse(MouseEventKind::Moved, area.x + 5, row_y));
    let buf = draw_frame(&mut agent, area);
    let row: String = (0..area.width)
        .map(|x| cell_symbol(&buf, x, row_y))
        .collect::<Vec<_>>()
        .concat();
    assert!(
        row.contains('\u{2197}') && row.contains("[stop]"),
        "hovered dock row must show [↗][stop]: {row:?}"
    );
    let view_x = (0..area.width)
        .find(|x| cell_symbol(&buf, *x, row_y) == "\u{2197}")
        .expect("[↗] cell");
    let stop_x = (0..area.width)
        .rev()
        .find(|x| cell_symbol(&buf, *x, row_y) == "s")
        .expect("[stop] cell");
    let _ = agent.handle_mouse(&mouse(MouseEventKind::Moved, stop_x, row_y));
    let _ = draw_frame(&mut agent, area);
    let outcome = agent.handle_mouse(&mouse(
        MouseEventKind::Down(MouseButton::Left),
        stop_x,
        row_y,
    ));
    assert!(
        matches!(outcome, InputOutcome::Action(Action::KillBgTask(ref id)) if id == "bg-1"),
        "clicking the painted [stop] must kill the task, got {outcome:?}"
    );
    let _ = agent.handle_mouse(&mouse(MouseEventKind::Moved, view_x, row_y));
    let _ = draw_frame(&mut agent, area);
    let outcome = agent.handle_mouse(&mouse(
        MouseEventKind::Down(MouseButton::Left),
        view_x,
        row_y,
    ));
    assert!(
        matches!(outcome, InputOutcome::Changed),
        "clicking the painted [↗] must open the task viewer, got {outcome:?}"
    );
    assert!(
        agent.block_viewer.is_some(),
        "the [↗] click must open the bg task viewer"
    );
}
fn dock_row_has_tasks(buf: &Buffer, dock: Rect) -> bool {
    if dock.height == 0 {
        return false;
    }
    (dock.y..dock.bottom()).any(|y| {
        let text: String = (0..buf.area().width)
            .map(|x| buf[(x, y)].symbol())
            .collect();
        text.contains("Tasks")
    })
}
#[test]
fn ctrl_g_hides_and_shows_painted_dock() {
    crate::views::dock::set_enabled_for_test(true);
    let mut agent = make_agent();
    insert_running_task(&mut agent, "bg-1");
    let area = Rect::new(0, 0, 80, 30);
    let registry = ActionRegistry::defaults();
    let ctrl_g = Event::Key(crossterm::event::KeyEvent::new(
        crossterm::event::KeyCode::Char('g'),
        KeyModifiers::CONTROL,
    ));
    let buf = draw_frame(&mut agent, area);
    assert!(agent.dock_shown);
    assert!(dock_row_has_tasks(&buf, agent.pane_areas.dock));
    assert!(matches!(
        agent.handle_input(&ctrl_g, &registry),
        InputOutcome::Changed
    ));
    let buf = draw_frame(&mut agent, area);
    assert!(agent.dock_on && agent.dock_hidden);
    assert!(!agent.dock_shown);
    assert_eq!(agent.pane_areas.dock.height, 0);
    assert!(!dock_row_has_tasks(&buf, agent.pane_areas.dock));
    assert!(matches!(
        agent.handle_input(&ctrl_g, &registry),
        InputOutcome::Changed
    ));
    let buf = draw_frame(&mut agent, area);
    assert!(agent.dock_shown && !agent.dock_hidden);
    assert!(dock_row_has_tasks(&buf, agent.pane_areas.dock));
}

#[test]
fn clicking_idle_cue_reveals_an_actionable_task_even_below_twelve_rows() {
    crate::views::dock::set_enabled_for_test(false);
    let mut agent = make_agent();
    insert_running_task(&mut agent, "bg-1");
    let area = Rect::new(0, 0, 26, 10);
    let _ = draw_frame(&mut agent, area);
    assert_eq!(agent.pane_areas.tasks.height, 0);
    let cue = agent.hit_watching_cue.rect.unwrap();
    let click = Event::Mouse(mouse(MouseEventKind::Down(MouseButton::Left), cue.x, cue.y));
    let registry = ActionRegistry::defaults();
    let _ = agent.handle_input(&click, &registry);
    let buf = draw_frame(&mut agent, area);
    let tasks = agent.pane_areas.tasks;
    assert_eq!(tasks.height, 2);
    assert!(
        find_symbol(&buf, "↗")
            .into_iter()
            .any(|(x, y)| tasks.contains((x, y).into()))
    );
    let cue = agent.hit_watching_cue.rect.unwrap();
    let click = Event::Mouse(mouse(MouseEventKind::Down(MouseButton::Left), cue.x, cue.y));
    let _ = agent.handle_input(&click, &registry);
    let _ = draw_frame(&mut agent, area);
    assert_eq!(agent.pane_areas.tasks.height, 0);
}

#[test]
fn viewer_footer_follows_search_filter_and_selection() {
    use crossterm::event::{KeyCode, KeyEvent};

    for mode in ['/', 'f', 'v'] {
        let mut app = crate::app::app_view::tests::test_app_with_agent();
        let agent = app.agents.values_mut().next().unwrap();
        insert_running_task(agent, "bg-1");
        assert!(agent.show_bg_task_viewer("bg-1"));
        let area = Rect::new(0, 0, 80, 24);
        let _ = draw_frame(agent, area);
        let _ = app.handle_input(&Event::Key(KeyEvent::new(
            KeyCode::Char(mode),
            KeyModifiers::NONE,
        )));
        let agent = app.agents.values_mut().next().unwrap();
        let buf = draw_frame(agent, area);
        let labels = agent
            .shortcut_hits
            .iter()
            .map(|(r, _)| {
                (r.x..r.right())
                    .map(|x| cell_symbol(&buf, x, r.y))
                    .collect::<String>()
            })
            .collect::<Vec<_>>();
        let visual = mode == 'v';
        if visual {
            assert_eq!(labels.first().unwrap(), "Esc:clear");
            assert!(!labels.iter().any(|label| label == "v:select"));
        } else {
            assert_eq!(labels, ["Esc:back", "Enter:apply"]);
        }
        let r = agent.shortcut_hits.first().unwrap().0;
        let _ = app.handle_input(&Event::Mouse(mouse(
            MouseEventKind::Down(MouseButton::Left),
            r.right() - 1,
            r.y,
        )));
        let viewer = app.active_agent().unwrap().block_viewer.as_ref().unwrap();
        assert!(viewer.list_state.input_mode().is_none());
        assert!(!viewer.list_state.visual_mode);
    }
}

#[test]
fn compact_viewer_keeps_search_match_above_input() {
    use crate::scrollback::block::RenderBlock;
    use crate::views::block_viewer::BlockViewerPane;
    use crossterm::event::{KeyCode, KeyEvent};

    let mut app = crate::app::app_view::tests::test_app_with_agent();
    let agent = app.agents.values_mut().next().unwrap();
    let id = agent.scrollback.push_block(RenderBlock::agent_message(
        "# 复核 Review\n\n> one **alpha**\n\nsecond\n\nthird",
    ));
    let viewer =
        BlockViewerPane::for_markdown(id, agent.scrollback.get_by_id(id).unwrap()).unwrap();
    agent.show_block_viewer(viewer);
    let area = Rect::new(0, 0, 26, 10);
    let _ = draw_frame(agent, area);
    for key in ['/', 'a'] {
        let _ = app.handle_input(&Event::Key(KeyEvent::new(
            KeyCode::Char(key),
            KeyModifiers::NONE,
        )));
    }
    let buf = draw_frame(app.agents.values_mut().next().unwrap(), area);
    let row = |y| {
        (0..area.width)
            .map(|x| cell_symbol(&buf, x, y))
            .collect::<String>()
    };
    let input = (0..area.height)
        .find(|&y| row(y).contains("search: a"))
        .unwrap();
    assert!((0..input).any(|y| row(y).contains("alpha")), "{buf:?}");
}

#[test]
fn compact_directory_viewer_shows_first_file_and_scrolls_to_last() {
    use crate::input::mouse::{ScrollConfig, ScrollConfigOverrides, ScrollInputMode};
    use crate::scrollback::block::RenderBlock;
    use crate::scrollback::blocks::{ListDirToolCallBlock, ToolCallBlock};
    use crate::terminal::{MultiplexerKind, TerminalName};
    use crate::views::block_viewer::BlockViewerPane;

    let mut app = crate::app::app_view::tests::test_app_with_agent();
    let agent = app.agents.values_mut().next().unwrap();
    let list = ListDirToolCallBlock::new("src/复核").with_output("main.rs\nalpha.rs\n说明.md");
    let id = agent
        .scrollback
        .push_block(RenderBlock::ToolCall(ToolCallBlock::ListDir(list)));
    let entry = agent.scrollback.get_by_id(id).unwrap();
    assert!(entry.block.has_normal_fullscreen_viewer());
    agent.show_block_viewer(BlockViewerPane::for_list_dir(id, entry).unwrap());
    let area = Rect::new(0, 0, 26, 10);
    let contains = |buf: &Buffer, text: &str| {
        (0..area.height).any(|y| {
            (0..area.width)
                .map(|x| cell_symbol(buf, x, y))
                .collect::<String>()
                .contains(text)
        })
    };
    assert!(contains(&draw_frame(agent, area), "main.rs"));
    app.scroll_config = ScrollConfig::from_terminal_context(
        TerminalName::Unknown,
        MultiplexerKind::Undetected,
        ScrollConfigOverrides {
            events_per_tick: Some(1),
            wheel_lines_per_tick: Some(3),
            mode: Some(ScrollInputMode::Wheel),
            speed_multiplier: Some(1.0),
            ..Default::default()
        },
    );
    let mut now = std::time::Instant::now();
    for (kind, expected) in [
        (MouseEventKind::ScrollDown, ".md"),
        (MouseEventKind::ScrollUp, "main.rs"),
    ] {
        now += std::time::Duration::from_millis(200);
        let _ = app.handle_input_at_with_paste_provenance(
            &Event::Mouse(mouse(kind, 6, 5)),
            now,
            crate::app::app_view::PasteProvenance::Terminal,
        );
        let buf = draw_frame(app.agents.values_mut().next().unwrap(), area);
        assert!(contains(&buf, expected), "{buf:?}");
    }
}

#[test]
fn compact_viewer_selection_shares_header_without_displacing_content() {
    use crate::views::block_viewer::BlockViewerPane;
    use crossterm::event::{KeyCode, KeyEvent};

    for (width, expected) in [(18, "3 lines"), (26, "Selected: 3 lines")] {
        let mut app = crate::app::app_view::tests::test_app_with_agent();
        let agent = app.agents.values_mut().next().unwrap();
        agent.show_block_viewer(BlockViewerPane::for_plain_text(
            "Title",
            "one\ntwo\nthree\nfour\nfive",
        ));
        let area = Rect::new(0, 0, width, 10);
        let _ = draw_frame(agent, area);
        for key in ['v', 'j', 'j'] {
            let _ = app.handle_input(&Event::Key(KeyEvent::new(
                KeyCode::Char(key),
                KeyModifiers::NONE,
            )));
        }
        let agent = app.agents.values_mut().next().unwrap();
        let buf = draw_frame(agent, area);
        let close = agent
            .block_viewer
            .as_ref()
            .unwrap()
            .modal
            .close_button_rect
            .unwrap();
        let row = |y| {
            (0..width)
                .map(|x| cell_symbol(&buf, x, y))
                .collect::<String>()
        };
        let header = row(close.y);
        assert!(header.contains(expected), "{header}");
        assert!(header.contains(" [x]"), "{header}");
        assert_eq!(
            agent
                .block_viewer
                .as_ref()
                .unwrap()
                .list_state
                .viewport_height(),
            4
        );
    }
}

#[test]
fn viewer_empty_filter_offers_recovery_and_restores_content_on_click() {
    use crate::views::block_viewer::BlockViewerPane;
    use crossterm::event::{KeyCode, KeyEvent};

    let mut app = crate::app::app_view::tests::test_app_with_agent();
    let agent = app.agents.values_mut().next().unwrap();
    agent.show_block_viewer(BlockViewerPane::for_plain_text("Title", "alpha\nbeta"));
    let area = Rect::new(0, 0, 80, 20);
    let _ = draw_frame(agent, area);
    for key in [KeyCode::Char('f'), KeyCode::Char('z'), KeyCode::Enter] {
        let _ = app.handle_input(&Event::Key(KeyEvent::new(key, KeyModifiers::NONE)));
        let _ = draw_frame(app.agents.values_mut().next().unwrap(), area);
    }
    let agent = app.agents.values_mut().next().unwrap();
    let buf = draw_frame(agent, area);
    let text = |buf: &Buffer, r: Rect| {
        (r.x..r.right())
            .map(|x| cell_symbol(buf, x, r.y))
            .collect::<String>()
    };
    let contains = |buf: &Buffer, word: &str| {
        (0..area.height).any(|y| text(buf, Rect::new(0, y, area.width, 1)).contains(word))
    };
    assert!(contains(&buf, "No matches"));
    let labels: Vec<_> = agent
        .shortcut_hits
        .iter()
        .map(|(r, _)| text(&buf, *r))
        .collect();
    assert_eq!(labels, ["Esc:clear", "/:search", "f:filter"]);
    let clear = agent.shortcut_hits[0].0;
    let _ = app.handle_input(&Event::Mouse(mouse(
        MouseEventKind::Down(MouseButton::Left),
        clear.x,
        clear.y,
    )));
    let agent = app.agents.values_mut().next().unwrap();
    let buf = draw_frame(agent, area);
    assert!(
        agent
            .block_viewer
            .as_ref()
            .unwrap()
            .list_state
            .matcher()
            .is_none()
    );
    assert!(contains(&buf, "alpha"));
    assert!(!contains(&buf, "No matches"));
    assert!(contains(&buf, "Esc:close"));
}

#[test]
fn selected_reply_buttons_hover_and_click_where_painted() {
    use crate::scrollback::RenderBlock;
    let _guard = crate::theme::cache::pin_theme();
    let mut app = crate::app::app_view::tests::test_app_with_agent();
    let agent = app.agents.values_mut().next().unwrap();
    let area = Rect::new(0, 0, 48, 22);
    let mut appearance = agent.scrollback.appearance().clone();
    appearance.scrollback.display.selection_buttons = true;
    agent.scrollback.set_appearance(appearance.clone());
    agent
        .scrollback
        .push_block(RenderBlock::user_prompt("前一条消息"));
    agent
        .scrollback
        .push_block(RenderBlock::agent_message("Review reply"));
    let _ = draw_frame(agent, area);
    agent.set_active_pane(super::AgentPane::Scrollback, true);
    agent.scrollback.set_selected(Some(1));
    let frame = draw_frame(agent, area);
    let copy = agent.hit_sb_copy.rect.unwrap();
    let view = agent.hit_sb_view.rect.unwrap();
    assert_eq!((copy.right() + 1, copy.y), (view.x, view.y));
    assert_eq!(cell_symbol(&frame, copy.right(), copy.y), " ");
    let theme = crate::theme::Theme::current();
    for (rect, icon) in [
        (copy, crate::glyphs::copy_icon()),
        (view, crate::glyphs::enlarge()),
    ] {
        let (x, y) = (rect.x, rect.y);
        assert_eq!(cell_symbol(&frame, x, y), icon);
        assert_eq!(frame.cell((x, y)).unwrap().fg, theme.text_secondary);
        let _ = agent.handle_mouse(&mouse(MouseEventKind::Moved, x, y));
        let hovered = draw_frame(agent, area);
        let cell = hovered.cell((x, y)).unwrap();
        assert_eq!(cell.fg, theme.text_primary);
        assert!(cell.modifier.contains(ratatui::style::Modifier::BOLD));
        let outcome = agent.handle_mouse(&mouse(MouseEventKind::Down(MouseButton::Left), x, y));
        if rect == copy {
            assert!(matches!(
                outcome,
                InputOutcome::Action(Action::CopyBlockContent)
            ));
        } else {
            assert!(matches!(
                outcome,
                InputOutcome::Action(Action::OpenBlockViewer)
            ));
        }
    }
    appearance.scrollback.display.selection_buttons = false;
    agent.scrollback.set_appearance(appearance);
    let _ = draw_frame(agent, area);
    assert!(agent.hit_sb_copy.rect.is_none() && agent.hit_sb_view.rect.is_none());
}

#[test]
fn viewer_chrome_close_tracks_all_three_cells_and_clears_on_resize() {
    use crate::views::block_viewer::BlockViewerPane;

    let _guard = crate::theme::cache::pin_theme();
    let theme = crate::theme::Theme::current();
    let area = Rect::new(0, 0, 26, 12);
    for offset in 0..3 {
        let mut app = crate::app::app_view::tests::test_app_with_agent();
        let agent = app.agents.values_mut().next().unwrap();
        agent.show_block_viewer(BlockViewerPane::for_plain_text("Title", "one\ntwo"));
        let frame = draw_frame(agent, area);
        let rect = agent
            .block_viewer
            .as_ref()
            .unwrap()
            .modal
            .close_button_rect
            .unwrap();
        let (x, y) = (rect.x + offset, rect.y);
        assert_eq!(
            cell_symbol(&frame, x, y),
            ["[", "x", "]"][usize::from(offset)]
        );
        assert_eq!(frame.cell((x, y)).unwrap().fg, theme.text_secondary);
        let _ = agent.handle_input(
            &Event::Mouse(mouse(MouseEventKind::Moved, x, y)),
            &ActionRegistry::defaults(),
        );
        let hovered = draw_frame(agent, area);
        assert!(
            hovered
                .cell((x, y))
                .unwrap()
                .modifier
                .contains(ratatui::style::Modifier::BOLD)
        );
        let _ = draw_frame(agent, Rect::new(0, 0, 11, 8));
        let modal = &agent.block_viewer.as_ref().unwrap().modal;
        assert!(
            modal.close_button_rect.is_none() && modal.popup_area.is_none() && !modal.close_hovered
        );
        let _ = draw_frame(agent, area);
        let _ = agent.handle_input(
            &Event::Mouse(mouse(MouseEventKind::Down(MouseButton::Left), x, y)),
            &ActionRegistry::defaults(),
        );
        assert!(agent.block_viewer.is_none());
    }
}

#[test]
fn viewer_chrome_file_actions_clear_on_resize() {
    use crate::views::file_search::line_viewer::{LineViewerState, render_line_viewer};
    let theme = crate::theme::Theme::default();
    let mut state =
        LineViewerState::open_markdown_content("很长的文档文件名.md", "Text".into(), None).unwrap();
    let area = Rect::new(1, 2, 36, 16);
    let mut buf = Buffer::empty(area);
    let cwd = std::path::Path::new(".");
    render_line_viewer(&mut buf, area, &mut state, cwd, &theme, 0);
    let close = state.close_button_area.unwrap();
    let full = state.fullscreen_button_area.unwrap();
    assert_eq!(full.right(), close.x);
    state.close_hovered = true;
    render_line_viewer(&mut buf, Rect::new(1, 2, 10, 6), &mut state, cwd, &theme, 0);
    assert!(
        state.close_button_area.is_none()
            && state.fullscreen_button_area.is_none()
            && !state.close_hovered
    );
    render_line_viewer(&mut buf, area, &mut state, cwd, &theme, 0);
    assert_eq!(state.close_button_area, Some(close));
    for x in [close.x + 1, full.x + 2] {
        assert_eq!(buf.cell((x, close.y)).unwrap().fg, theme.text_secondary);
    }
}

#[test]
fn viewer_chrome_plan_actions_wrap_and_survive_fullscreen_round_trip() {
    use crate::views::file_search::line_viewer::LineViewerState;

    let registry = ActionRegistry::defaults();
    for (width, height) in [(18, 10), (26, 12), (36, 16), (48, 22), (80, 30), (120, 40)] {
        let mut app = crate::app::app_view::tests::test_app_with_agent();
        let agent = app.agents.values_mut().next().unwrap();
        let mut viewer =
            LineViewerState::open_markdown_content("review.md", "Review\n\n- first".into(), None)
                .unwrap();
        viewer.plan_mut().feedback_active = true;
        agent.line_viewer = Some(viewer);
        let area = Rect::new(0, 0, width, height);
        for fullscreen in [false, true, false] {
            let frame = draw_frame(agent, area);
            let v = agent.line_viewer.as_ref().unwrap();
            assert_eq!(v.fullscreen, fullscreen);
            assert!(v.close_button_area.is_none());
            let body = v.last_popup_area.unwrap();
            assert!(body.height >= 2);
            assert!(
                (body.y..body.bottom())
                    .any(|y| (body.x..body.right()).any(|x| cell_symbol(&frame, x, y) == "R"))
            );
            let plan = v.plan_ref().unwrap();
            let actions = [
                (plan.approve_button_area, "a"),
                (plan.send_button_area, "s"),
                (plan.comment_button_area, "c"),
                (plan.copy_button_area, "y"),
                (plan.abandon_button_area, "q"),
            ];
            assert!(actions.iter().all(|(r, _)| r.is_some()), "{width}x{height}");
            for (i, (rect, key)) in actions.iter().enumerate() {
                if let Some(rect) = rect {
                    assert!(rect.y > body.bottom() && rect.right() <= body.right());
                    assert_eq!(cell_symbol(&frame, rect.x, rect.y), *key);
                    assert!(
                        actions[..i]
                            .iter()
                            .all(|(old, _)| old.is_none_or(|old| !old.intersects(*rect)))
                    );
                }
            }
            let fs = v.fullscreen_button_area.unwrap();
            let _ = agent.handle_input(
                &Event::Mouse(mouse(
                    MouseEventKind::Down(MouseButton::Left),
                    fs.x + 1,
                    fs.y,
                )),
                &registry,
            );
        }
    }
}

#[test]
fn plan_comment_count_is_part_of_the_comment_button() {
    use crate::views::plan_approval_view::{PlanApprovalFocus, PlanComment};

    let registry = ActionRegistry::defaults();
    for (width, height) in [(18, 10), (20, 12), (120, 40)] {
        let mut agent = make_agent();
        let mut approval = super::test_fixtures::make_plan_approval_view_state();
        approval.comments.push(PlanComment {
            id: 1,
            line_range: 0..1,
            text: "Existing note".into(),
        });
        agent.plan_approval_view = Some(approval);
        agent.reopen_plan_approval();
        let frame = draw_frame(&mut agent, Rect::new(0, 0, width, height));
        let viewer = agent.line_viewer.as_ref().unwrap();
        let plan = viewer.plan_ref().unwrap();
        let approve = plan.approve_button_area.unwrap();
        assert_eq!(cell_symbol(&frame, approve.x, approve.y), "a");
        let comment = plan.comment_button_area.unwrap();
        let x = comment.right() - 1;
        if width == 120 {
            assert_eq!(
                cell_symbol(&frame, x, comment.y),
                crate::glyphs::filled_dot().to_string()
            );
        }
        let _ = agent.handle_input(
            &Event::Mouse(mouse(MouseEventKind::Down(MouseButton::Left), x, comment.y)),
            &registry,
        );
        assert_eq!(
            agent.plan_approval_view.as_ref().unwrap().focus,
            PlanApprovalFocus::Commenting
        );
    }
}

#[test]
fn painted_skills_filter_cycles_on_click() {
    use crate::views::extensions_modal::{
        ExtensionsModalState, ExtensionsTab, StatusFilter, TabDataState,
    };

    let mut agent = make_agent();
    let mut modal = ExtensionsModalState::new(ExtensionsTab::Skills);
    modal.skills_data = TabDataState::Loaded(vec![]);
    agent.extensions_modal = Some(modal);
    let buf = draw_frame(&mut agent, Rect::new(0, 0, 100, 32));
    let area = agent
        .extensions_modal
        .as_ref()
        .unwrap()
        .picker_state
        .filter_area
        .unwrap();
    let x = area.right() - 1;
    assert_eq!(cell_symbol(&buf, x, area.y), "f");
    let _ = agent.handle_extensions_modal_mouse(&mouse(
        MouseEventKind::Down(MouseButton::Left),
        x,
        area.y,
    ));
    let state = agent.extensions_modal.as_ref().unwrap();
    assert_eq!(state.skills_filter, StatusFilter::Enabled);
}

#[test]
fn painted_session_filter_dispatches_on_click() {
    use crate::views::modal::{ActiveModal, session_picker_modal};

    let mut agent = make_agent();
    agent.active_modal = Some(session_picker_modal(None));
    if let Some(ActiveModal::SessionPicker { loading, .. }) = agent.active_modal.as_mut() {
        *loading = false;
    }
    let buf = draw_frame(&mut agent, Rect::new(0, 0, 100, 32));
    let Some(ActiveModal::SessionPicker { state, .. }) = agent.active_modal.as_ref() else {
        panic!()
    };
    let area = state.filter_area.unwrap();
    let x = area.right() - 1;
    assert_eq!(cell_symbol(&buf, x, area.y), "f");
    let click = mouse(MouseEventKind::Down(MouseButton::Left), x, area.y);
    let outcome = agent.handle_modal_mouse_with_registry(&click, &ActionRegistry::defaults());
    assert!(matches!(
        outcome,
        InputOutcome::Action(Action::CycleSessionSourceFilter)
    ));
}
#[test]
fn plan_draft_footer_keeps_text_until_explicit_save_or_cancel() {
    use crate::views::plan_approval_view::PlanApprovalFocus;
    let registry = ActionRegistry::defaults();
    for casual in [false, true] {
        for save in [false, true] {
            for (width, height) in [(18, 10), (80, 30)] {
                let mut agent = make_agent();
                agent.plan_approval_view =
                    Some(super::test_fixtures::make_plan_approval_view_state());
                agent.reopen_plan_approval();
                if casual {
                    agent.plan_approval_view = None;
                    let plan = agent.line_viewer.as_mut().unwrap().plan_mut();
                    plan.feedback_active = false;
                    plan.show_action_buttons = true;
                }
                let area = Rect::new(0, 0, width, height);
                let _ = draw_frame(&mut agent, area);
                let click = |agent: &mut AgentView, x, y| {
                    let _ = agent.handle_input(
                        &Event::Mouse(mouse(MouseEventKind::Down(MouseButton::Left), x, y)),
                        &registry,
                    );
                };
                let comment = agent
                    .line_viewer
                    .as_ref()
                    .unwrap()
                    .plan_ref()
                    .unwrap()
                    .comment_button_area
                    .unwrap();
                agent.prompt.set_text("original notes");
                click(&mut agent, comment.x, comment.y);
                agent.prompt.set_text("draft");
                let frame = draw_frame(&mut agent, area);
                let viewer = agent.line_viewer.as_ref().unwrap();
                let plan = viewer.plan_ref().unwrap();
                let body = viewer.last_popup_area.unwrap();
                assert!(body.height >= 2);
                assert!(viewer.close_button_area.is_none());
                assert!(
                    plan.comment_button_area.is_none()
                        && plan.approve_button_area.is_none()
                        && plan.send_button_area.is_none()
                        && plan.abandon_button_area.is_none()
                );
                let accept = plan.save_comment_area.unwrap();
                let cancel = plan.cancel_comment_area.unwrap();
                assert_eq!(cell_symbol(&frame, accept.x, accept.y), "E");
                assert_eq!(cell_symbol(&frame, cancel.x, cancel.y), "E");
                assert!(!accept.intersects(cancel));
                click(&mut agent, body.x, body.bottom());
                click(&mut agent, body.x + 3, body.y);
                assert_eq!(agent.prompt.text(), "draft");
                let action = if save { accept } else { cancel };
                click(&mut agent, action.right() - 1, action.y);
                assert_eq!(agent.prompt.text(), "original notes");
                let comments = if casual {
                    assert!(!agent.is_casual_commenting());
                    &agent.plan_comments
                } else {
                    let approval = agent.plan_approval_view.as_ref().unwrap();
                    assert_eq!(approval.focus, PlanApprovalFocus::Preview);
                    &approval.comments
                };
                assert_eq!(comments.len(), usize::from(save));
                if save {
                    assert_eq!(comments.first().unwrap().text, "draft");
                }
                let _ = draw_frame(&mut agent, area);
                let plan = agent.line_viewer.as_ref().unwrap().plan_ref().unwrap();
                assert!(plan.save_comment_area.is_none() && plan.cancel_comment_area.is_none());
                assert!(plan.comment_button_area.is_some());
            }
        }
    }
}

fn click_painted_label(agent: &mut AgentView, buf: &Buffer, rect: Rect, expected: &str) {
    let text: String = (rect.x..rect.right())
        .map(|x| cell_symbol(buf, x, rect.y))
        .collect();
    assert_eq!(text, expected);
    let registry = ActionRegistry::defaults();
    for x in rect.x..rect.right() {
        let _ = agent.handle_input(
            &Event::Mouse(mouse(MouseEventKind::Moved, x, rect.y)),
            &registry,
        );
    }
    let _ = agent.handle_input(
        &Event::Mouse(mouse(
            MouseEventKind::Down(MouseButton::Left),
            rect.right() - 1,
            rect.y,
        )),
        &registry,
    );
}

#[test]
fn focused_queue_keeps_stop_clickable_across_short_resizes() {
    crate::views::dock::set_enabled_for_test(false);
    for count in [1, 5] {
        let mut agent = super::test_fixtures::running_agent_local_only();
        for i in 2..=count {
            agent.session.enqueue_prompt(format!("排队 {i}"));
        }
        agent.queue.sync_from_merged(
            &agent.session.pending_prompts,
            &agent.shared_queue,
            None,
            None,
            &agent.send_now_painted_blocks,
        );
        let ids = agent.queue.entry_ids();
        agent
            .queue
            .list_state
            .select_by_id(*ids.last().expect("queued prompt"));
        for height in [24, 12, 10, 9, 8, 7, 11, 24] {
            let buf = draw_frame(&mut agent, Rect::new(0, 0, 40, height));
            let stop = agent
                .hit_cancel_button
                .rect
                .expect("stop remains available");
            let text: String = (stop.x..stop.right())
                .map(|x| cell_symbol(&buf, x, stop.y))
                .collect();
            assert_eq!(text, " [stop]", "height {height}");
            assert!(agent.pane_areas.scrollback.height > 0);
            assert!(agent.pane_areas.prompt.height > 0);
            assert!(stop.y > agent.pane_areas.queue.bottom());
            assert!(stop.y < agent.pane_areas.prompt.y);
            let queue = agent.pane_areas.queue;
            assert!(
                (queue.y..queue.bottom()).any(|y| {
                    let row: String = (queue.x..queue.right())
                        .map(|x| cell_symbol(&buf, x, y))
                        .collect();
                    row.contains(&format!("#{count}")) && row.contains("[cancel]")
                }),
                "selected row at height {height}"
            );
            let event = mouse(
                MouseEventKind::Down(MouseButton::Left),
                stop.right() - 1,
                stop.y,
            );
            let outcome = agent.handle_input(&Event::Mouse(event), &ActionRegistry::defaults());
            assert!(matches!(outcome, InputOutcome::Action(Action::CancelTurn)));
            assert_eq!(agent.session.pending_prompts.len(), count);
        }
    }
}

#[test]
fn painted_close_targets_retire_with_their_panes() {
    use super::AgentPane;
    use aster_shell::tools::{TodoItem, TodoStatus};
    crate::views::dock::set_enabled_for_test(false);
    for width in [80, 36] {
        let area = Rect::new(0, 0, width, 30);
        let mut agent = super::test_fixtures::running_agent_local_only();
        let buf = draw_frame(&mut agent, area);
        let rect = agent.hit_queue_close.rect.expect("queue close");
        click_painted_label(&mut agent, &buf, rect, crate::glyphs::ballot_x_button());
        assert_eq!(agent.active_pane, AgentPane::Scrollback);
        let _ = draw_frame(&mut agent, area);
        assert!(agent.hit_queue_close.rect.is_none());
        assert_eq!(agent.session.pending_prompts.len(), 1);

        let mut agent = make_agent();
        agent.todo.apply_plan_update(vec![TodoItem {
            content: "Check output".into(),
            priority: Default::default(),
            status: TodoStatus::InProgress,
            meta: None,
        }]);
        agent.todo.overlay.focused = true;
        agent.set_active_pane(AgentPane::Todo, false);
        let buf = draw_frame(&mut agent, area);
        let rect = agent.hit_todo_close.rect.expect("todo close");
        click_painted_label(&mut agent, &buf, rect, crate::glyphs::ballot_x());
        assert_eq!(agent.active_pane, AgentPane::Scrollback);
        let _ = draw_frame(&mut agent, area);
        assert!(agent.hit_todo_close.rect.is_none());

        let mut agent = make_agent();
        insert_running_task(&mut agent, "bg-1");
        let _ = draw_frame(&mut agent, area);
        agent.tasks.overlay.focused = true;
        agent.set_active_pane(AgentPane::Tasks, false);
        let buf = draw_frame(&mut agent, area);
        let rect = agent.hit_bg_close.rect.expect("tasks close");
        click_painted_label(&mut agent, &buf, rect, crate::glyphs::ballot_x());
        assert_eq!(agent.active_pane, AgentPane::Scrollback);
        let _ = draw_frame(&mut agent, area);
        assert!(agent.hit_bg_close.rect.is_none());
        assert!(!agent.hit_bg_close.hovered);
    }
}

#[test]
fn painted_close_target_tracks_subagent_resize_and_exit() {
    let mut agent = super::test_fixtures::parent_with_child("child");
    agent.open_subagent_fullscreen("child".into());
    let area = Rect::new(0, 0, 36, 20);
    let _ = draw_frame(&mut agent, area);
    let rect = agent.hit_subagent_frame_close.rect.expect("child close");
    let _ = draw_frame(&mut agent, Rect::new(0, 0, 8, 4));
    assert!(agent.hit_subagent_frame_close.rect.is_none());
    let buf = draw_frame(&mut agent, area);
    click_painted_label(&mut agent, &buf, rect, "[✗]");
    assert!(agent.active_subagent.is_none());
    assert!(agent.hit_subagent_frame_close.rect.is_none());
    assert!(!agent.hit_subagent_frame_close.hovered);
}

#[test]
fn painted_plugin_actions_dispatch_and_retire_the_row() {
    use super::CtaPhase;
    for (width, install, retry) in [
        (22, "[Install]", "[Retry]"),
        (80, "[Install ctrl+/]", "[Retry ctrl+/]"),
    ] {
        for failed in [false, true] {
            for dismiss in [false, true] {
                let mut agent = make_agent();
                agent.session.session_id = Some("session".into());
                agent.plugin_cta.source_url_or_path =
                    Some(aster_plugin_marketplace::OFFICIAL_SOURCE_GIT_URL.into());
                agent.plugin_cta.phase = if failed {
                    CtaPhase::Error {
                        plugin_relative_path: "plugins/example".into(),
                        name: "example".into(),
                        message: "offline".into(),
                    }
                } else {
                    CtaPhase::Matched {
                        plugin_relative_path: "plugins/example".into(),
                        name: "example".into(),
                    }
                };
                let area = Rect::new(2, 3, width, 1);
                let mut buf = Buffer::empty(area);
                agent.draw_plugin_cta(&mut buf, area, &crate::theme::Theme::current());
                if width == 22 {
                    let name: String = (area.x..area.right())
                        .map(|x| cell_symbol(&buf, x, area.y))
                        .collect();
                    assert!(name.trim_start().starts_with("example "), "{name:?}");
                }
                let (target, label) = if dismiss {
                    (agent.plugin_cta.hit_dismiss.rect, "[x]")
                } else {
                    (
                        agent.plugin_cta.hit_connect.rect,
                        if failed { retry } else { install },
                    )
                };
                click_painted_label(&mut agent, &buf, target.expect("plugin action"), label);
                if dismiss {
                    assert!(matches!(agent.plugin_cta.phase, CtaPhase::Hidden));
                    assert!(agent.plugin_cta.dismissed.contains("example"));
                } else {
                    assert!(matches!(
                        agent.plugin_cta.phase,
                        CtaPhase::Installing { .. }
                    ));
                }
                assert_eq!(agent.pending_effects.len(), 1);
                assert!(agent.plugin_cta.hit_connect.rect.is_none());
                assert!(agent.plugin_cta.hit_dismiss.rect.is_none());
            }
        }
    }
}

#[test]
fn compact_goal_detail_keeps_phase_and_elapsed_time_readable() {
    let mut agent = make_agent();
    agent.goal_state = Some(crate::app::agent::GoalDisplayState::test_stub());
    agent.show_goal_detail = true;
    let area = Rect::new(0, 0, 32, 14);
    agent.last_terminal_size = (area.width, area.height);
    let buf = draw_frame(&mut agent, area);
    let title = agent.hit_goal_close.rect.expect("open detail").y;
    let row = |y| {
        (0..area.width)
            .map(|x| cell_symbol(&buf, x, y))
            .collect::<String>()
    };
    assert!(row(title + 1).contains("Active · Executing"));
    let usage = row(title + 2);
    assert!(usage.contains("0 tokens · "));
    assert!(
        usage
            .split_once("0 tokens · ")
            .unwrap()
            .1
            .starts_with(|c: char| c.is_ascii_digit())
    );
}

#[test]
fn goal_close_retires_hover_and_hit_on_exit() {
    let mut agent = make_agent();
    let area = Rect::new(0, 0, 80, 30);
    agent.goal_state = Some(crate::app::agent::GoalDisplayState::test_stub());
    let _ = draw_frame(&mut agent, area);
    let goal = agent.hit_goal_status.rect.expect("goal chip");
    let registry = ActionRegistry::defaults();
    let click = Event::Mouse(mouse(
        MouseEventKind::Down(MouseButton::Left),
        goal.x,
        goal.y,
    ));
    let _ = agent.handle_input(&click, &registry);
    assert!(agent.show_goal_detail);
    let buf = draw_frame(&mut agent, area);
    let rect = agent.hit_goal_close.rect.expect("goal close");
    click_painted_label(&mut agent, &buf, rect, "[✗]");
    assert!(!agent.show_goal_detail);
    let _ = draw_frame(&mut agent, area);
    assert!(agent.hit_goal_close.rect.is_none());
    assert!(!agent.hit_goal_close.hovered);
    let _ = agent.handle_input(&click, &registry);
    let _ = draw_frame(&mut agent, area);
    assert!(agent.hit_goal_close.rect.is_some());
    assert!(!agent.hit_goal_close.hovered);
}

#[test]
fn plan_feedback_status_retains_hover_and_reopens_review() {
    let mut agent = make_agent();
    agent.session.state = crate::app::agent::AgentState::TurnRunning;
    agent.plan_mode_active = true;
    agent.plan_approval_view = Some(super::test_fixtures::make_plan_approval_view_state());
    let area = Rect::new(0, 0, 80, 30);
    let _ = draw_frame(&mut agent, area);
    let hit = agent.hit_plan_approval_status.rect.expect("plan approval");
    let registry = ActionRegistry::defaults();
    let _ = agent.handle_input(
        &Event::Mouse(mouse(MouseEventKind::Moved, hit.x, hit.y)),
        &registry,
    );
    let _ = draw_frame(&mut agent, area);
    assert!(agent.hit_plan_approval_status.hovered);
    let _ = agent.handle_input(
        &Event::Mouse(mouse(MouseEventKind::Down(MouseButton::Left), hit.x, hit.y)),
        &registry,
    );
    assert!(agent.line_viewer.is_some());
}

#[test]
fn compact_plan_status_keeps_the_label_and_click_target_together() {
    for (has_plan, label) in [(true, "Plan approval"), (false, "No plan")] {
        let mut agent = make_agent();
        agent.session.state = crate::app::agent::AgentState::TurnRunning;
        agent.plan_mode_active = true;
        let mut approval = super::test_fixtures::make_plan_approval_view_state();
        approval.has_plan = has_plan;
        agent.plan_approval_view = Some(approval);
        let area = Rect::new(0, 0, 20, 10);
        agent.last_terminal_size = (area.width, area.height);
        let buf = draw_frame(&mut agent, area);
        let hit = agent.hit_plan_approval_status.rect.expect("visible status");
        click_painted_label(
            &mut agent,
            &buf,
            hit,
            &format!("{} {label}", crate::glyphs::diamond_filled()),
        );
        assert!(agent.line_viewer.is_some());
    }
}

fn long_question_agent() -> AgentView {
    use crate::views::prompt_widget::StashedPrompt;
    use crate::views::question_view::QuestionViewState;
    use aster_tools::implementations::grok_build::ask_user_question::{Question, QuestionOption};
    let mut agent = make_agent();
    let options = (0..32)
        .map(|i| QuestionOption {
            label: format!("Choice {i}"),
            description: "Answer".into(),
            preview: None,
            id: None,
        })
        .collect();
    let question = Question {
        question: "Choose one".into(),
        options,
        multi_select: Some(false),
        id: None,
    };
    agent.question_view = Some(QuestionViewState::new(
        "ask".into(),
        vec![question],
        StashedPrompt::default(),
    ));
    agent
}

#[test]
fn compact_question_shows_an_option_above_the_complete_submit_button() {
    let mut agent = long_question_agent();
    for (width, height, expected) in [
        (20, 10, ""),
        (32, 14, ""),
        (40, 16, "↑/↓ navigate"),
        (60, 20, "↑/↓ navigate · y copy"),
    ] {
        agent.last_terminal_size = (width, height);
        let buf = draw_frame(&mut agent, Rect::new(0, 0, width, height));
        let track = agent
            .hit_question_scrollbar
            .rect
            .expect("at least one option");
        let row: String = (0..width).map(|x| cell_symbol(&buf, x, track.y)).collect();
        assert!(row.contains("Choice"), "{width}×{height}: {row}");
        let &[('\n', button)] = agent.question_nav_buttons.as_slice() else {
            panic!("expected a submit button at {width} columns");
        };
        let freeform: String = (0..width)
            .map(|x| cell_symbol(&buf, x, track.bottom()))
            .collect();
        let placeholder = match width {
            20 => "Other",
            32 => "Type answer",
            _ => "Type your answer here",
        };
        assert!(
            freeform.contains(placeholder),
            "{width}×{height}: {freeform}"
        );
        assert!(track.bottom() < button.y);
        let hints: String = (4..button.x)
            .map(|x| cell_symbol(&buf, x, button.y))
            .collect();
        assert_eq!(hints.trim(), expected);
        let label: String = (button.x..button.right())
            .map(|x| cell_symbol(&buf, x, button.y))
            .collect();
        assert_eq!(label, " Enter:submit ");
    }
}

#[test]
fn single_row_question_scrollbar_jumps_between_endpoints_without_dragging() {
    let mut agent = long_question_agent();
    let area = Rect::new(0, 0, 40, 16);
    agent.last_terminal_size = (area.width, area.height);
    let _ = draw_frame(&mut agent, area);
    for (symbol, offset) in [("▼", 31), ("▲", 0)] {
        let buf = draw_frame(&mut agent, area);
        let rect = agent.hit_question_scrollbar.rect.expect("one-row control");
        assert_eq!(rect.height, 1);
        click_painted_label(&mut agent, &buf, rect, symbol);
        assert!(!agent.question_scrollbar_dragging);
        assert_eq!(
            agent
                .question_view
                .as_ref()
                .unwrap()
                .per_question_scroll
                .first(),
            Some(&offset)
        );
    }
}

#[test]
fn timeline_jump_preserves_dashboard_header() {
    use crate::scrollback::RenderBlock;

    let _theme = crate::theme::cache::pin_theme();
    let mut app = crate::app::app_view::tests::test_app_with_agent();
    let agent = app.agents.values_mut().next().unwrap();
    let area = Rect::new(0, 0, 60, 16);
    agent.last_terminal_size = (area.width, area.height);
    let mut appearance = agent.scrollback.appearance().clone();
    appearance.show_timeline = true;
    agent.scrollback.set_appearance(appearance);
    for i in 0..20 {
        agent
            .scrollback
            .push_block(RenderBlock::user_prompt(format!("Question {i}")));
        agent
            .scrollback
            .push_block(RenderBlock::agent_message("Answer"));
    }
    let header = |buf: &Buffer| {
        (0..area.width)
            .map(|x| cell_symbol(buf, x, 0))
            .collect::<String>()
    };
    let before = header(&draw_frame(agent, area));
    assert!(before.contains("[Dashboard]"), "{before}");
    let rail = agent.timeline_rail.as_ref().unwrap();
    let x = rail.rect.right() - 1;
    let y = rail.ticks_y;
    let _ = app.handle_input(&Event::Mouse(mouse(
        MouseEventKind::Down(MouseButton::Left),
        x,
        y,
    )));
    let agent = app.agents.values_mut().next().unwrap();
    let after = draw_frame(agent, area);
    assert_eq!(header(&after), before);
}

#[test]
fn short_question_click_uses_the_painted_freeform_row() {
    for (width, height) in [(24, 10), (36, 14), (60, 20)] {
        let mut agent = long_question_agent();
        agent.park_focused_card();
        agent.last_terminal_size = (width, height);
        let _ = draw_frame(&mut agent, Rect::new(0, 0, width, height));
        let row = agent.hit_question_scrollbar.rect.unwrap().bottom();
        let click = mouse(MouseEventKind::Down(MouseButton::Left), 6, row);
        let _ = agent.handle_input(&Event::Mouse(click), &ActionRegistry::defaults());
        assert_eq!(
            agent.question_view.as_ref().unwrap().focus,
            crate::views::question_view::QuestionFocus::InputMode
        );
    }
}

#[test]
fn short_cancel_card_routes_all_four_choices() {
    use crate::views::modal::{CancelTurnChoice, CancelTurnViewState};

    for (width, height) in [(24, 10), (36, 14), (60, 20)] {
        for (index, choice) in CancelTurnChoice::ALL.into_iter().enumerate() {
            let mut agent = make_agent();
            agent.cancel_turn_view = Some(CancelTurnViewState {
                active_idx: 0,
                running_count: 2,
            });
            agent.park_focused_card();
            agent.last_terminal_size = (width, height);
            let buf = draw_frame(&mut agent, Rect::new(0, 0, width, height));
            assert_eq!(agent.cancel_turn_buttons.len(), CancelTurnChoice::ALL.len());
            let rect = agent.cancel_turn_buttons[index];
            let label: String = (rect.x..rect.right())
                .map(|x| cell_symbol(&buf, x, rect.y))
                .collect();
            assert!(label.contains(choice.label()), "{label}");
            let click = mouse(MouseEventKind::Down(MouseButton::Left), rect.x + 1, rect.y);
            let out = agent.handle_input(&Event::Mouse(click), &ActionRegistry::defaults());
            assert!(
                matches!(out,InputOutcome::Action(Action::CancelTurnChoice(selected)) if selected==choice)
            );
        }
    }
}

#[test]
fn compact_permissions_match_visible_choices() {
    use crate::views::permission_view::PermissionFocus;
    use agent_client_protocol as acp;
    for (w, h) in [(24, 10), (36, 14), (60, 20)] {
        let mut agent = make_agent();
        let mut permission = super::test_fixtures::make_followup_permission_state();
        permission.focus = PermissionFocus::Options;
        permission.options = [
            ("once", "Allow once", acp::PermissionOptionKind::AllowOnce),
            ("deny", "Deny", acp::PermissionOptionKind::RejectOnce),
        ]
        .into_iter()
        .map(|(id, label, kind)| {
            acp::PermissionOption::new(
                acp::PermissionOptionId::new(std::sync::Arc::from(id)),
                label.to_owned(),
                kind,
            )
        })
        .collect();
        agent.permission_queue.push_back(permission);
        agent.park_focused_card();
        agent.last_terminal_size = (w, h);
        let buf = draw_frame(&mut agent, Rect::new(0, 0, w, h));
        let mut hits = Vec::new();
        for row in 0..h {
            let line: String = (0..w).map(|col| cell_symbol(&buf, col, row)).collect();
            let hit = agent.permission_item_at(6, row);
            if let Some(index) = hit {
                assert!(line.contains(["Allow once", "No, reject"][index]), "{line}");
                if index == 1 && w <= 36 {
                    assert!(line.trim_end().ends_with("No, reject"), "{line}");
                }
                hits.push(index);
            }
        }
        assert_eq!(hits, [0, 1]);
    }
}

#[test]
fn pattern_editor_keeps_the_last_permission_choice_visible() {
    use crate::views::permission_view::{PatternEditState, PermissionFocus};
    use agent_client_protocol as acp;

    for (w, h) in [(24, 10), (36, 14), (60, 20)] {
        let mut agent = make_agent();
        let mut permission = super::test_fixtures::make_followup_permission_state();
        permission.focus = PermissionFocus::PatternEdit;
        permission.options = ["A", "B", "C", "D"]
            .into_iter()
            .map(|label| {
                acp::PermissionOption::new(
                    acp::PermissionOptionId::new(std::sync::Arc::from(label)),
                    label.to_owned(),
                    acp::PermissionOptionKind::AllowOnce,
                )
            })
            .collect();
        permission.bash_command_raw = Some("cargo test".into());
        agent.permission_queue.push_back(permission);
        agent.permission_pattern_edit = Some(PatternEditState::new("cargo test"));
        agent.last_terminal_size = (w, h);
        let buf = draw_frame(&mut agent, Rect::new(0, 0, w, h));
        let mut seen = Vec::new();
        for row in 0..h {
            let line: String = (0..w).map(|x| cell_symbol(&buf, x, row)).collect();
            if let Some(i) = agent.permission_item_at(6, row) {
                assert!(line.trim_end().ends_with(["A", "B", "C", "D"][i]), "{line}");
                seen.push(i);
            }
        }
        assert_eq!(seen, [0, 1, 2, 3], "{w}×{h}");
    }
}

#[test]
fn question_freeform_button_submits_without_reentering_edit_mode() {
    for (w, h) in [(24, 10), (80, 24)] {
        let mut agent = long_question_agent();
        agent.last_terminal_size = (w, h);
        let area = Rect::new(0, 0, w, h);
        let _ = draw_frame(&mut agent, area);
        let y = agent.hit_question_scrollbar.rect.expect("options").bottom();
        let registry = ActionRegistry::defaults();
        let click = |x, y| Event::Mouse(mouse(MouseEventKind::Down(MouseButton::Left), x, y));
        let _ = agent.handle_input(&click(6, y), &registry);
        let (tx, mut rx) = tokio::sync::oneshot::channel();
        agent.question_view.as_mut().unwrap().response_tx = Some(tx);
        agent.prompt.set_text_preserving("custom reply");
        let buf = draw_frame(&mut agent, area);
        let &[('\n', button)] = agent.question_nav_buttons.as_slice() else {
            panic!("expected Enter")
        };
        let row: String = (0..w).map(|x| cell_symbol(&buf, x, button.y)).collect();
        let outcome = agent.handle_input(&click(button.x + 1, button.y), &registry);
        let response = rx.try_recv().expect("submitted").expect("success");
        let payload: serde_json::Value = serde_json::from_str(response.0.get()).unwrap();
        assert_eq!(
            payload["annotations"]["Choose one"]["notes"],
            "custom reply"
        );
        assert!(agent.question_view.is_none(), "{row} {outcome:?}");
        assert!(
            row.contains("Enter:submit") && !row.contains("navigate"),
            "{row}"
        );
    }
}

#[test]
fn compact_plan_clears_header_fragments_at_both_edges() {
    let mut agent = make_agent();
    agent.last_terminal_size = (24, 10);
    agent.plan_approval_view = Some(super::test_fixtures::make_plan_approval_view_state());
    agent.reopen_plan_approval();
    let buf = draw_frame(&mut agent, Rect::new(0, 0, 24, 10));
    let row: String = (0..24).map(|x| cell_symbol(&buf, x, 0)).collect();
    assert!(
        row.trim().starts_with('╭') && row.trim().ends_with('╮'),
        "{row}"
    );
}

#[test]
fn narrow_permission_labels_mark_truncation_without_splitting_wide_characters() {
    use agent_client_protocol as acp;
    let mut agent = make_agent();
    let mut permission = super::test_fixtures::make_followup_permission_state();
    permission.options = vec![acp::PermissionOption::new(
        acp::PermissionOptionId::new(std::sync::Arc::from("once")),
        "允许这一次测试".to_owned(),
        acp::PermissionOptionKind::AllowOnce,
    )];
    agent.permission_queue.push_back(permission);
    for (width, label) in [(24, "允许这一次…"), (40, "允许这一次测试")] {
        agent.last_terminal_size = (width, 14);
        let buf = draw_frame(&mut agent, Rect::new(0, 0, width, 14));
        let y = (0..14)
            .find(|&y| agent.permission_item_at(6, y) == Some(0))
            .unwrap();
        let row: String = (0..width).map(|x| cell_symbol(&buf, x, y)).collect();
        assert!(row.replace(' ', "").ends_with(label), "{row}");
    }
}

#[test]
fn shallow_cancel_panel_keeps_four_independent_click_targets() {
    use crate::views::modal::{CancelTurnChoice, CancelTurnViewState, render_cancel_turn_panel};
    for width in [50, 80, 124] {
        for height in 2..=5 {
            let area = Rect::new(1, 7 - height, width, height);
            let mut buf = Buffer::empty(Rect::new(0, 0, width + 2, 7));
            let mut agent = make_agent();
            let state = CancelTurnViewState {
                active_idx: 3,
                running_count: 2,
            };
            render_cancel_turn_panel(&mut buf, area, &state, true, &mut agent.cancel_turn_buttons);
            agent.cancel_turn_view = Some(state);
            assert_eq!(agent.cancel_turn_buttons.len(), 4);
            for (index, choice) in CancelTurnChoice::ALL.into_iter().enumerate() {
                let rect = agent.cancel_turn_buttons[index];
                assert_eq!(rect.intersection(area), rect);
                let label: String = (rect.x..rect.right())
                    .map(|x| cell_symbol(&buf, x, rect.y))
                    .collect();
                assert!(label.contains(choice.label()), "{label}");
                for x in [rect.x, rect.right() - 1] {
                    let out = agent.handle_cancel_turn_mouse(&mouse(
                        MouseEventKind::Down(MouseButton::Left),
                        x,
                        rect.y,
                    ));
                    assert!(
                        matches!(out,InputOutcome::Action(Action::CancelTurnChoice(selected)) if selected==choice)
                    );
                }
            }
        }
    }
}

#[test]
fn narrow_cancel_panel_tracks_the_selected_choice_and_preserves_its_click_index() {
    use crate::views::modal::{CancelTurnChoice, CancelTurnViewState, render_cancel_turn_panel};
    for height in 2..=3 {
        for (index, choice) in CancelTurnChoice::ALL.into_iter().enumerate() {
            let mut agent = make_agent();
            let area = Rect::new(0, 7 - height, 24, height);
            let mut buf = Buffer::empty(Rect::new(0, 0, 24, 7));
            let state = CancelTurnViewState {
                active_idx: index,
                running_count: 2,
            };
            render_cancel_turn_panel(&mut buf, area, &state, true, &mut agent.cancel_turn_buttons);
            agent.cancel_turn_view = Some(state);
            let rect = agent.cancel_turn_buttons[index];
            let label: String = (rect.x..rect.right())
                .map(|x| cell_symbol(&buf, x, rect.y))
                .collect();
            assert!(label.contains(choice.label()), "{label}");
            let out = agent.handle_cancel_turn_mouse(&mouse(
                MouseEventKind::Down(MouseButton::Left),
                rect.x + 1,
                rect.y,
            ));
            assert!(
                matches!(out,InputOutcome::Action(Action::CancelTurnChoice(selected)) if selected==choice)
            );
        }
    }
}

fn permission_with_four_choices() -> crate::views::permission_view::PermissionViewState {
    use acp::PermissionOptionKind::*;
    use agent_client_protocol as acp;
    let mut state = super::test_fixtures::make_followup_permission_state();
    state.title = "Write README.md?".to_owned();
    state.options = [
        ("once", "Allow once", AllowOnce),
        ("all", "Always allow", AllowAlways),
        ("block", "Always deny", RejectAlways),
        ("reject", "Deny", RejectOnce),
    ]
    .into_iter()
    .map(|(id, name, kind)| {
        acp::PermissionOption::new(
            acp::PermissionOptionId::new(std::sync::Arc::from(id)),
            name.to_owned(),
            kind,
        )
    })
    .collect();
    state
}

#[test]
fn short_permission_panel_follows_selection_and_hits_original_index() {
    use crate::views::permission_view::{PermissionFocus, render_permission_view};
    let area = Rect::new(1, 2, 32, 3);
    let mut agent = make_agent();
    let mut permission = permission_with_four_choices();
    permission.focus = PermissionFocus::Options;
    permission.active_idx = 3;
    agent.permission_queue.push_back(permission);
    agent.pane_areas.prompt = area;
    let mut buf = Buffer::empty(area);
    render_permission_view(
        &mut buf,
        area,
        &agent.permission_queue[0],
        "",
        None,
        None,
        &crate::theme::Theme::current(),
        true,
    );
    for (row, expected, idx) in [(3, "Always deny", 2), (4, "No, reject", 3)] {
        let line: String = (area.x..area.right())
            .map(|col| cell_symbol(&buf, col, row))
            .collect();
        assert!(line.contains(expected), "{line}");
        assert_eq!(agent.permission_item_at(6, row), Some(idx));
    }
}

#[test]
fn permission_followup_does_not_overwrite_later_choices() {
    let mut agent = make_agent();
    let mut permission = permission_with_four_choices();
    permission.options.swap(1, 3);
    permission.active_idx = 1;
    agent.permission_queue.push_back(permission);
    agent.park_focused_card();
    agent.last_terminal_size = (36, 24);
    agent
        .prompt
        .set_text("请先确认文件是否已经更新，再继续。请先查看已有内容。");
    let buf = draw_frame(&mut agent, Rect::new(0, 0, 36, 24));
    for (index, expected) in [(2, "Always deny"), (3, "Always allow")] {
        let row = (0..24)
            .find(|&y| agent.permission_item_at(6, y) == Some(index))
            .unwrap();
        let line: String = (0..36).map(|col| cell_symbol(&buf, col, row)).collect();
        assert!(line.contains(expected), "{line}");
    }
}

#[test]
fn double_click_on_scrolled_permission_keeps_the_painted_id_after_redraw() {
    use crate::views::permission_view::PermissionFocus;
    use agent_client_protocol as acp;
    let mut agent = make_agent();
    let mut permission = permission_with_four_choices();
    permission.focus = PermissionFocus::Options;
    permission.options = (0..12)
        .map(|i| {
            acp::PermissionOption::new(
                acp::PermissionOptionId::new(std::sync::Arc::<str>::from(format!("choice-{i}"))),
                format!("Choice {i}"),
                acp::PermissionOptionKind::AllowOnce,
            )
        })
        .collect();
    permission.active_idx = 11;
    agent.permission_queue.push_back(permission);
    agent.park_focused_card();
    let area = Rect::new(0, 0, 40, 14);
    agent.last_terminal_size = (area.width, area.height);
    let before = draw_frame(&mut agent, area);
    let row = (0..area.height)
        .find(|&y| {
            (0..area.width)
                .map(|x| cell_symbol(&before, x, y))
                .collect::<String>()
                .contains("Choice 10")
        })
        .expect("penultimate choice should be visible");
    let click = Event::Mouse(mouse(MouseEventKind::Down(MouseButton::Left), 12, row));
    let registry = ActionRegistry::defaults();
    assert!(matches!(
        agent.handle_input(&click, &registry),
        InputOutcome::Changed
    ));
    assert_eq!(agent.permission_queue[0].active_idx, 10);
    let after = draw_frame(&mut agent, area);
    let line: String = (0..area.width)
        .map(|x| cell_symbol(&after, x, row))
        .collect();
    assert!(line.contains("Choice 10"), "{line}");
    assert!(matches!(agent.handle_input(&click, &registry),
        InputOutcome::Action(Action::PermissionSelect(id)) if id.0.as_ref() == "choice-10"));
}

#[test]
fn file_search_resize_keeps_all_available_rows_above_prompt_and_clickable() {
    let mut agent = make_agent();
    agent.set_active_pane(super::AgentPane::Prompt, true);
    agent.prompt.set_text("@src");
    agent.prompt.set_cursor(4);
    let context = crate::views::file_search::context::detect("@src", 4).unwrap();
    agent.prompt.file_search.set_test_state(
        context,
        (0..5)
            .map(|idx| aster_workspace::file_system::FuzzyMatchResult {
                path: nucleo::Utf32String::from(format!("src/file{idx}.rs").as_str()),
                score: 100,
                indices: vec![],
                is_dir: false,
            })
            .collect(),
        4,
    );
    for h in [8, 10, 12, 14, 24] {
        let area = Rect::new(0, 0, 48, h);
        agent.last_terminal_size = (area.width, area.height);
        let buf = draw_frame(&mut agent, area);
        let Some(rect) = agent.dropdown_items_area else {
            assert!(agent.pane_areas.prompt.y < 3);
            continue;
        };
        assert!(
            rect.bottom() < agent.pane_areas.prompt.y,
            "{rect:?} {:?}",
            agent.pane_areas.prompt
        );
        assert_eq!(
            usize::from(rect.height) + agent.prompt.file_search.scroll_offset(),
            5
        );
        for y in rect.y..rect.bottom() {
            let index = 5 - usize::from(rect.bottom() - y);
            let line: String = (rect.x..rect.right())
                .map(|x| cell_symbol(&buf, x, y))
                .collect();
            assert!(line.contains(&format!("file{index}.rs")), "{h} {y} {line}");
        }
    }
    let rect = agent.dropdown_items_area.unwrap();
    let _ = agent.handle_mouse(&mouse(
        MouseEventKind::Down(MouseButton::Left),
        rect.x + 4,
        rect.y + 1,
    ));
    assert!(
        agent.prompt.text().contains("src/file1.rs"),
        "{}",
        agent.prompt.text()
    );
}

#[test]
fn search_bar_waits_for_current_results_before_showing_a_count() {
    use crate::scrollback::block::RenderBlock;
    let mut agent = make_agent();
    agent
        .scrollback
        .push_block(RenderBlock::agent_message("needle"));
    let area = Rect::new(0, 0, 80, 20);
    let _ = draw_frame(&mut agent, area);
    agent.open_scrollback_search(Some("needle"));
    let bar = |agent: &mut AgentView| {
        draw_frame(agent, area)
            .content()
            .chunks(area.width as usize)
            .map(|row| row.iter().map(|cell| cell.symbol()).collect::<String>())
            .find(|line| line.contains("search:"))
            .expect("visible search bar")
    };
    for (query, expected) in [("needle", "1/1"), ("absent", "no matches")] {
        let scrollback = &agent.scrollback;
        agent
            .scrollback_search
            .as_mut()
            .unwrap()
            .update_query(query, scrollback);
        assert!(bar(&mut agent).contains("searching…"));
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while !agent.poll_scrollback_search() {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        assert!(bar(&mut agent).contains(expected));
    }
    agent.open_scrollback_search(Some("["));
    assert!(bar(&mut agent).contains("bad pattern"));
}

#[test]
fn persona_detail_exposes_one_close_button_and_returns_to_agents() {
    use crate::views::agents_modal::AgentsModalState;
    use crate::views::persona_detail::PersonaDetailState;

    let root = tempfile::tempdir().unwrap();
    for width in [40, 80, 120] {
        let mut agent = make_agent();
        agent.agents_modal = Some(AgentsModalState::new(
            root.path(),
            &Default::default(),
            &Default::default(),
            None,
            None,
            None,
        ));
        agent.persona_detail = Some(PersonaDetailState::from_name_only("reviewer"));
        let area = Rect::new(0, 0, width, 28);
        for detail in [true, false] {
            let buf = draw_frame(&mut agent, area);
            let buttons: Vec<_> = buf
                .content()
                .iter()
                .enumerate()
                .filter(|(_, cell)| cell.symbol() == crate::glyphs::ballot_x())
                .map(|(i, _)| buf.pos_of(i))
                .collect();
            assert_eq!(buttons.len(), 1);
            let (x, y) = buttons[0];
            let click = Event::Mouse(mouse(MouseEventKind::Down(MouseButton::Left), x, y));
            let _ = agent.handle_input(&click, &ActionRegistry::defaults());
            assert!(agent.persona_detail.is_none());
            assert_eq!(agent.agents_modal.is_some(), detail);
        }
    }
}

#[test]
fn copy_notice_preserves_history_and_return_to_bottom() {
    use crate::scrollback::RenderBlock;

    let _guard = crate::theme::cache::pin_theme();
    for (width, height) in [(22, 18), (23, 36), (24, 18)] {
        let mut agent = make_agent();
        let area = Rect::new(0, 0, width, height);
        for i in 0..40 {
            agent
                .scrollback
                .push_block(RenderBlock::agent_message(format!("history {i:02}")));
        }
        let _ = draw_frame(&mut agent, area);
        for offset in 5..=8 {
            agent.scrollback.scroll_up(offset);
            let before = draw_frame(&mut agent, area);
            let arrow = agent.hit_follow_indicator.rect.expect("return to bottom");
            agent.show_toast("Copied!");
            let after = draw_frame(&mut agent, area);
            let mut shown = false;
            for y in 0..height {
                let mut line = String::new();
                for x in 0..width {
                    let symbol = before[(x, y)].symbol();
                    if symbol != " " {
                        assert_eq!(after[(x, y)].symbol(), symbol, "{width}x{height} ({x},{y})");
                    }
                    line.push_str(after[(x, y)].symbol());
                }
                shown |= line.contains("Copied!");
            }
            assert!(shown);
            assert_eq!(agent.hit_follow_indicator.rect, Some(arrow));
            let _ = agent.handle_input(
                &Event::Mouse(mouse(
                    MouseEventKind::Down(MouseButton::Left),
                    arrow.x + 1,
                    arrow.y,
                )),
                &ActionRegistry::defaults(),
            );
            let _ = draw_frame(&mut agent, area);
            assert!(!agent.scrollback.has_content_below());
            assert!(agent.hit_follow_indicator.rect.is_none());
            agent.toast = None;
        }
    }
}

#[test]
fn compact_follow_arrow_is_visible_outside_the_prompt() {
    use crate::scrollback::RenderBlock;

    let _guard = crate::theme::cache::pin_theme();
    for (width, height) in [(24, 8), (32, 12), (44, 16), (80, 20), (80, 21)] {
        let mut agent = make_agent();
        let area = Rect::new(0, 0, width, height);
        for i in 0..40 {
            agent
                .scrollback
                .push_block(RenderBlock::agent_message(format!("history {i:02}")));
        }
        let _ = draw_frame(&mut agent, area);
        agent.scrollback.scroll_up(9);
        let buf = draw_frame(&mut agent, area);
        let arrow = agent.hit_follow_indicator.rect.expect("return to bottom");
        let prompt = agent.pane_areas.prompt;
        assert!(!arrow.intersects(prompt), "{area:?} {arrow:?} {prompt:?}");
        assert_eq!(buf[(arrow.x + 1, arrow.y)].symbol(), "▼");
        let click = |x, y| Event::Mouse(mouse(MouseEventKind::Down(MouseButton::Left), x, y));
        let registry = ActionRegistry::defaults();
        let _ = agent.handle_input(&click(width / 2, prompt.y), &registry);
        assert!(agent.scrollback.has_content_below());
        let _ = agent.handle_input(&click(arrow.x + 1, arrow.y), &registry);
        assert!(!agent.scrollback.has_content_below());
        let _ = draw_frame(&mut agent, area);
        assert!(agent.hit_follow_indicator.rect.is_none());
    }
}

#[test]
fn image_copy_waits_for_delivery_and_reports_worker_failure() {
    for (delivery, expected) in [
        (Some(true), "Copied image"),
        (Some(false), "Image copy failed"),
        (None, "Image copy failed"),
    ] {
        let mut agent = make_agent();
        let (tx, rx) = std::sync::mpsc::channel();
        agent.image_copy_rx = Some(rx);
        agent.show_toast_ticks("Copying image…", 1);
        assert!(!agent.tick_toast());
        assert_eq!(agent.active_toast_message(), Some("Copying image…"));
        assert!(agent.tick_toast());
        assert!(agent.image_copy_rx.is_some());
        if let Some(ok) = delivery {
            tx.send(ok).unwrap();
        }
        drop(tx);
        assert!(agent.tick_toast());
        assert_eq!(agent.active_toast_message(), Some(expected));
        assert!(agent.image_copy_rx.is_none());
        assert!(!agent.tick_toast());
    }
}

#[test]
fn image_buttons_use_the_current_viewport_on_first_draw_and_resize() {
    use crate::scrollback::block::RenderBlock;
    use crate::scrollback::blocks::tool::{OtherToolCallBlock, ToolCallBlock};
    use crate::terminal::image::{GraphicsProtocol, set_protocol_for_test};

    let _protocol = set_protocol_for_test(GraphicsProtocol::Kitty);
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("pixel.png");
    image::RgbaImage::from_pixel(40, 20, image::Rgba([0, 0, 0, 255]))
        .save(&path)
        .unwrap();
    let mut agent = make_agent();
    agent
        .scrollback
        .push_block(RenderBlock::ToolCall(ToolCallBlock::Other(
            OtherToolCallBlock::new("image_gen", "saved image").with_media_ref(&path, false),
        )));
    for (w, h) in [(80, 24), (44, 16), (108, 36)] {
        let area = Rect::new(0, 0, w, h);
        let buf = draw_frame(&mut agent, area);
        let rows: Vec<String> = (0..h)
            .map(|y| (0..w).map(|x| cell_symbol(&buf, x, y)).collect())
            .collect();
        for (hits, label) in [
            (&agent.inline_media_hits.open_buttons, "[Open]"),
            (&agent.inline_media_hits.copy_image_buttons, "[Copy]"),
        ] {
            assert_eq!(hits.len(), 1, "{label} {w}×{h}: {rows:?}");
            let (rect, target) = &hits[0];
            assert_eq!(target, &path);
            assert!(rect.y < agent.pane_areas.scrollback.bottom());
            let text: String = (rect.x..rect.right())
                .map(|x| cell_symbol(&buf, x, rect.y))
                .collect();
            assert_eq!(text, label);
        }
        assert!(!rows.iter().any(|row| row.contains("Loading...")));
    }
}

#[test]
fn video_controls_and_install_hint_fit_narrow_cards() {
    use crate::scrollback::block::RenderBlock;
    use crate::scrollback::blocks::tool::{OtherToolCallBlock, ToolCallBlock};
    use crate::terminal::image::{GraphicsProtocol, set_protocol_for_test};

    let _protocol = set_protocol_for_test(GraphicsProtocol::Kitty);
    let _cmd =
        crate::inline_media_ffmpeg::set_ffmpeg_install_cmd_for_test(Some("! brew install ffmpeg"));
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("clip.mp4");
    std::fs::write(&path, []).unwrap();
    let mut png = Vec::new();
    image::RgbaImage::from_pixel(40, 20, image::Rgba([0, 0, 0, 255]))
        .write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png)
        .unwrap();

    for finished in [Some(false), Some(true), None] {
        let _ffmpeg = crate::inline_media_ffmpeg::set_ffmpeg_available_for_test(finished.is_some());
        let mut agent = make_agent();
        agent
            .scrollback
            .push_block(RenderBlock::ToolCall(ToolCallBlock::Other(
                OtherToolCallBlock::new("video_gen", "saved video").with_media_ref(&path, true),
            )));
        agent.inline_video = finished.map(|finished| super::InlineVideoState {
            path: path.clone(),
            frames: vec![png.clone(); 20],
            current_frame: 10,
            last_frame_time: std::time::Instant::now(),
            fps: 10.0,
            finished,
        });
        for width in [36, 24, 20, 18, 14, 36] {
            let buf = draw_frame(&mut agent, Rect::new(0, 0, width, 12));
            let row = |y| {
                (0..width)
                    .map(|x| cell_symbol(&buf, x, y))
                    .collect::<String>()
            };
            let hits = &agent.inline_media_hits;
            if let Some(stopped) = finished {
                let (poster, _) = hits.video_play_areas[0];
                let (open, _) = hits.open_buttons[0];
                assert!(
                    open.right() <= poster.right(),
                    "{width}: {open:?} outside {poster:?}"
                );
                assert!(row(open.y).contains("[Open]"));
                assert_eq!(hits.play_buttons.len(), usize::from(stopped));
                if stopped {
                    assert!(row(open.y).contains("[Play]"));
                } else {
                    assert!(row(open.y).contains("0:01"));
                }
            } else {
                let hint = (0..12).map(row).find(|s| s.contains("ffmpeg")).unwrap();
                assert!(
                    hint.starts_with(' ') && hint.ends_with(' '),
                    "{width}: {hint}"
                );
                assert!(
                    !(0..12)
                        .map(row)
                        .any(|s| s.contains("! brew") && !s.contains("! brew install ffmpeg"))
                );
            }
        }
    }
}

#[test]
fn mermaid_actions_follow_the_painted_row_across_resizes() {
    use crate::appearance::{RenderMermaid, cache::set_render_mermaid};
    use crate::scrollback::block::RenderBlock;
    use crate::scrollback::blocks::mermaid_content::AffordanceKind;

    set_render_mermaid(RenderMermaid::Auto);
    let mut agent = make_agent();
    agent.scrollback.push_block(RenderBlock::agent_message(
        "Diagram\n\n```mermaid\nflowchart LR\nA[Start] --> B[End]\n```\n\nResult",
    ));
    let full = ["[Open Image]", "[Copy Image Path]", "[Copy Source]"];
    for (width, labels) in [
        (96, full),
        (32, ["[Open]", "[Path]", "[Source]"]),
        (96, full),
    ] {
        let buf = draw_frame(&mut agent, Rect::new(0, 0, width, 20));
        let buttons = agent.inline_media_hits.mermaid_buttons.clone();
        assert_eq!(buttons.len(), 3);
        for ((rect, kind, _), label) in buttons.into_iter().zip(labels) {
            let painted: String = (rect.x..rect.right())
                .map(|x| cell_symbol(&buf, x, rect.y))
                .collect();
            assert_eq!(painted, label);
            if kind == AffordanceKind::CopySource {
                continue;
            }
            for x in [rect.x, rect.right() - 1] {
                agent.toast = None;
                for event in [
                    MouseEventKind::Down(MouseButton::Left),
                    MouseEventKind::Up(MouseButton::Left),
                ] {
                    let _ = agent.handle_mouse(&mouse(event, x, rect.y));
                }
                assert_eq!(agent.active_toast_message(), Some("Diagram not ready yet"));
            }
        }
        agent.toast = None;
    }
}
