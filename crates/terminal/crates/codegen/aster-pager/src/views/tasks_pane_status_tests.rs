use super::*;
use std::collections::{BTreeMap, HashMap};
use std::time::{Duration, Instant, SystemTime};

use ratatui::buffer::Buffer;
use ratatui::layout::Rect;

use crate::app::agent::{BgTaskState, BgTaskStatus};
use crate::appearance::LayoutConfig;

fn workflow_run(name: &str, status: &str) -> crate::views::workflows::WorkflowRunSnapshot {
    crate::views::workflows::WorkflowRunSnapshot {
        run_id: format!("wf_{name}"),
        name: name.to_owned(),
        objective: "objective".to_owned(),
        status: status.to_owned(),
        management_available: true,
        builtin: false,
        phases: Vec::new(),
        current_phase: Some("Scan".to_owned()),
        agents: Vec::new(),
        agent_budget: None,
        agents_used: 0,
        agents_reserved: 0,
        agents_remaining: None,
        agent_usage_incomplete: false,
        active_agents: 0,
        elapsed_ms: 5_000,
        received_at: Instant::now(),
        pause_message: None,
        result_summary: None,
    }
}

#[test]
fn status_counts_classify_retained_non_terminal_runs_as_paused() {
    let pane = TasksPane::new();
    let empty_bg = BTreeMap::new();
    let empty_subagents = HashMap::new();
    let empty_scheduled = HashMap::new();

    for status in [
        "user_paused",
        "back_off_paused",
        "no_progress_paused",
        "infra_paused",
        "blocked",
        "budget_limited",
        "paused",
        "future_retained_status",
    ] {
        let runs = [workflow_run(status, status)];
        assert_eq!(
            pane.status_counts(&empty_bg, &empty_subagents, &empty_scheduled, &runs,),
            TaskStatusCounts {
                running: 0,
                paused_workflows: 1,
            },
            "status {status} must remain visible as paused"
        );
    }

    for status in ["complete", "failed", "cancelled", "interrupted"] {
        let runs = [workflow_run(status, status)];
        assert_eq!(
            pane.status_counts(&empty_bg, &empty_subagents, &empty_scheduled, &runs,),
            TaskStatusCounts::default(),
            "terminal status {status} must not appear in the status bar"
        );
    }

    let runs = [
        workflow_run("active", "active"),
        workflow_run("paused", "user_paused"),
        workflow_run("failed", "failed"),
    ];
    assert_eq!(
        pane.status_counts(&empty_bg, &empty_subagents, &empty_scheduled, &runs,),
        TaskStatusCounts {
            running: 1,
            paused_workflows: 1,
        }
    );
}

#[test]
fn mixed_workflows_coalesce_children_and_keep_standalone_work_running() {
    let pane = TasksPane::new();
    let mut workflow_child_a =
        crate::app::agent_view::test_fixtures::running_subagent_info("workflow-child-a");
    workflow_child_a.attempt.workflow_run_id = Some("wf_active".into());
    let mut workflow_child_b =
        crate::app::agent_view::test_fixtures::running_subagent_info("workflow-child-b");
    workflow_child_b.attempt.workflow_run_id = Some("wf_paused".into());
    let standalone = crate::app::agent_view::test_fixtures::running_subagent_info("standalone");
    let subagents = HashMap::from([
        ("workflow-child-a".to_owned(), workflow_child_a),
        ("workflow-child-b".to_owned(), workflow_child_b),
        ("standalone".to_owned(), standalone),
    ]);
    let runs = [
        workflow_run("active", "active"),
        workflow_run("paused", "user_paused"),
    ];

    assert_eq!(
        pane.status_counts(&BTreeMap::new(), &subagents, &HashMap::new(), &runs),
        TaskStatusCounts {
            running: 2,
            paused_workflows: 1,
        }
    );
}

#[test]
fn active_to_paused_stays_visible_without_ticks_then_terminal_closes() {
    let mut pane = TasksPane::new();
    let active = [workflow_run("gate", "active")];
    pane.sync(&BTreeMap::new(), &HashMap::new(), &HashMap::new(), &active);
    assert!(pane.is_visible());
    assert!(pane.needs_tick());
    pane.overlay.focused = false;

    let paused = [workflow_run("gate", "user_paused")];
    pane.sync(&BTreeMap::new(), &HashMap::new(), &HashMap::new(), &paused);
    assert!(pane.is_visible());
    assert!(!pane.needs_tick());
    pane.sync(&BTreeMap::new(), &HashMap::new(), &HashMap::new(), &paused);
    assert!(pane.is_visible(), "paused-only syncs must not auto-close");

    let terminal = [workflow_run("gate", "complete")];
    pane.sync(
        &BTreeMap::new(),
        &HashMap::new(),
        &HashMap::new(),
        &terminal,
    );
    assert!(!pane.is_visible());
}

#[test]
fn running_bg_task_renders_elapsed_since_start_time() {
    // `TasksPane::new` pays first-use init (seconds). Start the 65s clock after that
    // so sync still samples the 65s bucket (`1m05`).
    let mut pane = TasksPane::new();
    pane.overlay.show();
    let start_time = SystemTime::now() - Duration::from_secs(65);
    let task = BgTaskState {
        task_id: "t-live".into(),
        tool_call_id: String::new(),
        command: "sleep 99".into(),
        description: None,
        cwd: String::new(),
        output_file: String::new(),
        status: BgTaskStatus::Running,
        start_time,
        end_time: None,
        exit_code: None,
        signal: None,
        stdout: String::new(),
        stdout_line_count: 0,
        truncated: false,
        pending_kill: false,
        kill_requested_at: None,
        scrollback_entry_id: None,
        is_monitor: false,
        restored_from_replay: false,
    };
    let mut bg_tasks = BTreeMap::new();
    bg_tasks.insert(task.task_id.clone(), task);

    pane.sync(&bg_tasks, &HashMap::new(), &HashMap::new(), &[]);

    let width = 80u16;
    let height = 16u16;
    let area = Rect::new(0, 0, width, height);
    let mut buf = Buffer::empty(area);
    pane.render(
        area,
        &mut buf,
        false,
        &LayoutConfig::default(),
        &bg_tasks,
        &HashMap::new(),
        &HashMap::new(),
    );
    let joined = (0..height)
        .map(|y| {
            (0..width)
                .filter_map(|x| buf.cell((x, y)).map(|cell| cell.symbol().to_string()))
                .collect::<String>()
        })
        .collect::<Vec<_>>()
        .join("\n");
    assert!(
        joined.contains("1m05"),
        "running entry must show elapsed since start_time, got:\n{joined}"
    );
}

#[test]
fn narrow_scheduled_rows_keep_status_separate_from_the_kill_button() {
    let _theme = crate::theme::cache::pin_theme();
    for (offset, status) in [(125, "(next in 2m"), (-30, "(due now)")] {
        let next = (Utc::now() + chrono::Duration::seconds(offset)).to_rfc3339();
        let scheduled = HashMap::from([(
            "loop".to_owned(),
            ScheduledTaskInfo {
                task_id: "loop".into(),
                prompt: "核对报告 and review the workspace".into(),
                human_schedule: "every 1m".into(),
                created_at: Instant::now(),
                next_fire_at: Some(next),
                tag: "loop".into(),
                last_subagent_id: None,
            },
        )]);
        let mut pane = TasksPane::new();
        pane.sync(&BTreeMap::new(), &HashMap::new(), &scheduled, &[]);
        for width in [36, 37, 48, 80, 120] {
            let area = Rect::new(0, 0, width, 4);
            let mut buf = Buffer::empty(area);
            pane.render(
                area,
                &mut buf,
                true,
                &LayoutConfig::default(),
                &BTreeMap::new(),
                &HashMap::new(),
                &scheduled,
            );
            let (_, button) = pane.kill_button_rects.first().expect("kill target");
            let text = (0..button.x)
                .map(|x| buf[(x, button.y)].symbol())
                .collect::<String>();
            assert!(text.contains(status), "{width}: {text}");
            assert!(text.trim_end().ends_with(')'), "{width}: {text}");
            assert!(text.ends_with(' '), "{width}: {text}");
            assert_eq!(buf[(button.x, button.y)].symbol(), "[");
        }
    }
}
