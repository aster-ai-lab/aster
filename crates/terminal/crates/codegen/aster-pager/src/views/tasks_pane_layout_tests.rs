use super::{BgTaskStatus, TasksPane, tests::make_bg_task};
use ratatui::{buffer::Buffer, layout::Rect};
use std::collections::{BTreeMap, HashMap};

#[test]
fn narrow_running_task_preserves_name_and_button_targets() {
    for width in [16, 20, 24, 36] {
        let mut task = make_bg_task("t", "cargo test", BgTaskStatus::Running);
        task.stdout_line_count = 12345;
        let tasks = BTreeMap::from([("t".to_owned(), task)]);
        let mut pane = TasksPane::new();
        pane.overlay.show();
        pane.sync(&tasks, &HashMap::new(), &HashMap::new(), &[]);
        let area = Rect::new(0, 0, width, 4);
        let mut buf = Buffer::empty(area);
        pane.render(
            area,
            &mut buf,
            false,
            &crate::appearance::LayoutConfig::default(),
            &tasks,
            &HashMap::new(),
            &HashMap::new(),
        );
        let row: String = (0..width).map(|x| buf[(x, 1)].symbol()).collect();
        assert!(row.contains("ca"), "{width} columns: {row}");
        for (hits, label) in [
            (&pane.view_button_rects, crate::glyphs::enlarge_button()),
            (&pane.kill_button_rects, crate::glyphs::ballot_x_button()),
        ] {
            let [(_, rect)] = hits.as_slice() else {
                panic!("expected one {label} in {row}")
            };
            let text: String = (rect.left()..rect.right())
                .map(|x| buf[(x, rect.y)].symbol())
                .collect();
            assert_eq!(text, label);
        }
    }
}

#[test]
fn empty_tasks_pane_clears_stale_kill_and_view_button_targets() {
    let task = make_bg_task("t", "cargo test", BgTaskStatus::Running);
    let tasks = BTreeMap::from([("t".to_owned(), task)]);
    let mut pane = TasksPane::new();
    pane.overlay.show();
    pane.sync(&tasks, &HashMap::new(), &HashMap::new(), &[]);
    let area = Rect::new(0, 0, 48, 4);
    let mut buf = Buffer::empty(area);
    pane.render(
        area,
        &mut buf,
        true,
        &crate::appearance::LayoutConfig::default(),
        &tasks,
        &HashMap::new(),
        &HashMap::new(),
    );
    assert!(!pane.kill_button_rects.is_empty());
    assert!(!pane.view_button_rects.is_empty());

    // Transition to an empty pane (all tasks finished / hidden) and re-render.
    pane.sync(&BTreeMap::new(), &HashMap::new(), &HashMap::new(), &[]);
    let mut empty_buf = Buffer::empty(area);
    pane.render(
        area,
        &mut empty_buf,
        true,
        &crate::appearance::LayoutConfig::default(),
        &BTreeMap::new(),
        &HashMap::new(),
        &HashMap::new(),
    );
    assert!(
        pane.kill_button_rects.is_empty(),
        "empty tasks pane must retire stale kill button rects"
    );
    assert!(
        pane.view_button_rects.is_empty(),
        "empty tasks pane must retire stale view button rects"
    );
}
