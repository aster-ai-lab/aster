use super::*;

fn open_terminal(root: &Path, args: &[&str], overrides: &[(&str, &str)]) -> PtySession {
    open_terminal_with_config(root, args, overrides, "").0
}

fn open_terminal_with_config(
    root: &Path,
    args: &[&str],
    overrides: &[(&str, &str)],
    additional_config: &str,
) -> (PtySession, Arc<Mutex<MockState>>) {
    let workspace = root.join("workspace");
    let home = root.join("home");
    std::fs::create_dir_all(&workspace).unwrap();
    std::fs::create_dir_all(&home).unwrap();
    let (address, state) = spawn_mock(&workspace.join("unused"), &workspace.join("late"));
    let config = write_acl(&home, &workspace, &format!("http://{address}/v1"));
    if !additional_config.is_empty() {
        std::fs::OpenOptions::new()
            .append(true)
            .open(&config)
            .unwrap()
            .write_all(additional_config.as_bytes())
            .unwrap();
    }
    let mut owned = child_env(&binaries::acp_binary(), &config, &home);
    owned.push((
        "ASTER_HOME".into(),
        home.join(".aster").display().to_string(),
    ));
    owned.push(("ASTER_DISABLE_CODEX_ACCOUNT".into(), "1".into()));
    owned.push(("TERM_PROGRAM".into(), "Apple_Terminal".into()));
    owned.push(("TMPDIR".into(), root.display().to_string()));
    owned.extend(
        overrides
            .iter()
            .map(|(key, value)| (key.to_string(), value.to_string())),
    );
    let env = owned
        .iter()
        .map(|(key, value)| (key.as_str(), value.as_str()))
        .collect::<Vec<_>>();
    let args = ["--no-plan"]
        .into_iter()
        .chain(args.iter().copied())
        .collect::<Vec<_>>();
    (
        open_pty_cleared(&tui_binary(), &args, &env, &workspace),
        state,
    )
}

fn wait_for_exit(pty: &mut PtySession, timeout: Duration) -> portable_pty::ExitStatus {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if let Some(status) = pty.child.try_wait().unwrap() {
            pty.drain();
            return status;
        }
        pty.pump(Duration::from_millis(40));
    }
    panic!("terminal did not exit within {timeout:?}\n{}", pty.screen());
}

fn send_turn(pty: &mut PtySession, prompt: &str) {
    pty.wait_for("ctrl+o transcript", Duration::from_secs(45));
    pty.type_text(prompt);
    pty.wait_for(prompt, Duration::from_secs(5));
    pty.enter();
    pty.wait_for(&format!("{prompt}-DONE"), Duration::from_secs(25));
    pty.wait_for("ctrl+o transcript", Duration::from_secs(5));
}

#[test]
fn terminal_lifecycle_reports_tool_budget_and_accepts_a_follow_up() {
    let root = tempfile::tempdir().unwrap();
    let (mut pty, _) = open_terminal_with_config(
        root.path(),
        &["--fullscreen"],
        &[],
        "max_tool_rounds = 1\nmemory { llm_extraction = false }\n",
    );
    let workspace = root.path().join("workspace");
    std::fs::write(workspace.join("budget-input.txt"), "BUDGET-INPUT-BODY").unwrap();
    pty.wait_for_frame(Duration::from_secs(45));
    pty.type_text("ROUND-BUDGET-ORACLE");
    pty.wait_for("ROUND-BUDGET-ORACLE", Duration::from_secs(5));
    pty.enter();
    pty.wait_for("stopped: tool budget reached", Duration::from_secs(20));

    let log = log_text(&workspace);
    let facts: Vec<_> = log
        .lines()
        .filter(|line| !line.is_empty())
        .map(aster_effect::parse_fact_json)
        .collect::<Result<_, _>>()
        .unwrap();
    assert_eq!(
        facts
            .iter()
            .filter(|fact| fact.kind == "budget.denied")
            .count(),
        1
    );
    assert_eq!(
        facts
            .iter()
            .filter(|fact| fact.kind == "tool.result")
            .count(),
        1
    );
    assert!(log.contains("BUDGET-INPUT-BODY"));
    assert!(!workspace.join("budget-overrun.txt").exists());

    pty.focus_composer();
    pty.type_text("QUEUE-BUDGET-RECOVERY");
    pty.wait_for("QUEUE-BUDGET-RECOVERY", Duration::from_secs(5));
    pty.enter();
    pty.wait_for("QUEUE-BUDGET-RECOVERY-DONE", Duration::from_secs(20));
    pty.type_text("/quit");
    pty.enter();
    assert!(wait_for_exit(&mut pty, Duration::from_secs(10)).success());
}

#[test]
fn terminal_lifecycle_fullscreen_command_preview_is_one_row() {
    let root = tempfile::tempdir().unwrap();
    let mut pty = open_terminal(
        root.path(),
        &["--fullscreen", "--yolo"],
        &[("PATH", "/usr/bin:/bin")],
    );
    std::fs::write(
        root.path().join("workspace/build.log"),
        "checking workspace\ncompiling\nfinished\n",
    )
    .unwrap();
    pty.wait_for_frame(Duration::from_secs(45));
    pty.type_text("COMMAND-PREVIEW-ORACLE");
    pty.wait_for("COMMAND-PREVIEW-ORACLE", Duration::from_secs(5));
    pty.enter();
    pty.wait_for("PREVIEW-DONE", Duration::from_secs(25));
    let screen = pty.pump(Duration::from_millis(300));
    eprintln!("{screen}");
    assert!(
        screen
            .lines()
            .any(|line| line.contains("╰ checking workspace") && line.contains("2 more lines")),
        "{screen}"
    );
    pty.type_text("/quit");
    pty.enter();
    assert!(wait_for_exit(&mut pty, Duration::from_secs(10)).success());
}

#[test]
fn terminal_lifecycle_minimal_resize_during_active_turn() {
    let root = tempfile::tempdir().unwrap();
    let (mut pty, state) = open_terminal_with_config(
        root.path(),
        &["--minimal"],
        &[],
        "memory { llm_extraction = false }\n",
    );
    send_turn(&mut pty, "QUEUE-WARMUP");
    let (release, held) = std::sync::mpsc::channel();
    state.lock().unwrap().queue_release = Some(held);
    pty.type_text("QUEUE-HOLD");
    pty.wait_for("QUEUE-HOLD", Duration::from_secs(5));
    pty.enter();
    let deadline = Instant::now() + Duration::from_secs(15);
    while state.lock().unwrap().queue_release.is_some() {
        assert!(
            Instant::now() < deadline,
            "provider never received the turn"
        );
        pty.pump(Duration::from_millis(40));
    }
    for rows in [7, 1, 7, 32] {
        let before = pty.raw.len();
        let size = PtySize {
            rows,
            cols: 124,
            pixel_width: 0,
            pixel_height: 0,
        };
        pty.master.resize(size).unwrap();
        pty.parser.set_size(rows, size.cols);
        pty.pump(Duration::from_millis(600));
        assert!(
            pty.raw[before..].windows(4).any(|w| w == b"\x1b[6n"),
            "no resize at {rows} rows"
        );
    }
    release.send(()).unwrap();
    pty.wait_for("QUEUE-HOLD-DONE", Duration::from_secs(15));
    send_turn(&mut pty, "QUEUE-AFTER-RESIZE");
    pty.type_text("/quit");
    pty.enter();
    assert!(wait_for_exit(&mut pty, Duration::from_secs(10)).success());
}

#[test]
fn terminal_lifecycle_minimal_resize_preserves_native_message_history() {
    let root = tempfile::tempdir().unwrap();
    let mut pty = open_terminal(root.path(), &["--minimal"], &[]);
    let first_reply = "QUEUE-NATIVE-HISTORY-0-DONE";
    for turn in 0..12 {
        send_turn(&mut pty, &format!("QUEUE-NATIVE-HISTORY-{turn}"));
    }
    assert!(!pty.screen().contains(first_reply));
    pty.parser.set_scrollback(40);
    assert!(pty.parser.screen().contents().contains(first_reply));
    pty.parser.set_scrollback(0);

    let before_resize = pty.raw.len();
    let size = PtySize {
        rows: 32,
        cols: 88,
        pixel_width: 0,
        pixel_height: 0,
    };
    pty.master.resize(size).unwrap();
    pty.parser.set_size(size.rows, size.cols);
    pty.pump(Duration::from_millis(600));
    send_turn(&mut pty, "QUEUE-NATIVE-HISTORY-RESIZED");
    let output = &pty.raw[before_resize..];
    assert!(
        output.windows(4).any(|bytes| bytes == b"\x1b[6n"),
        "Minimal did not adopt the resized viewport"
    );
    assert!(
        !output.windows(4).any(|bytes| bytes == b"\x1b[3J"),
        "resize purged the terminal's native history"
    );
    pty.parser.set_scrollback(usize::from(size.rows));
    assert!(pty.parser.screen().contents().contains(first_reply));
    pty.parser.set_scrollback(0);
    pty.type_text("/quit");
    pty.enter();
    assert!(wait_for_exit(&mut pty, Duration::from_secs(10)).success());
}

#[test]
fn terminal_lifecycle_rejects_oversized_paste_and_accepts_the_next_turn() {
    let root = tempfile::tempdir().unwrap();
    let mut pty = open_terminal(root.path(), &["--minimal"], &[]);
    pty.wait_for("ctrl+o transcript", Duration::from_secs(45));
    pty.type_text("keep this draft");
    pty.wait_for("keep this draft", Duration::from_secs(5));

    pty.write_bytes(b"\x1b[200~");
    let chunk = [b'x'; 32 * 1024];
    for _ in 0..128 {
        pty.write_bytes(&chunk);
    }
    pty.write_bytes(b"\r/quit\r\x1b[20");
    pty.write_bytes(b"1~");
    pty.wait_for(
        "Paste discarded. Limit: 4 MiB per paste.",
        Duration::from_secs(10),
    );
    assert!(pty.screen().contains("keep this draft"));
    assert!(pty.child.try_wait().unwrap().is_none());

    pty.write_bytes(b"\x15");
    pty.write_bytes(b"\x1b[200~QUEUE-PASTE-RECOVERY\x1b[201~");
    pty.wait_for("QUEUE-PASTE-RECOVERY", Duration::from_secs(5));
    pty.enter();
    pty.wait_for("QUEUE-PASTE-RECOVERY-DONE", Duration::from_secs(25));
    pty.wait_for("ctrl+o transcript", Duration::from_secs(5));
    pty.type_text("/quit");
    pty.pump(Duration::from_millis(100));
    pty.enter();
    assert!(wait_for_exit(&mut pty, Duration::from_secs(10)).success());
}

#[test]
fn terminal_lifecycle_resize_repaints_both_modes_and_preserves_the_draft() {
    for (mode, ready, resize_sequence) in [
        ("--minimal", "ctrl+o transcript", &b"\x1b[6n"[..]),
        ("--fullscreen", "mock/gpt", &b"\x1b[1;1H\x1b[J"[..]),
    ] {
        let root = tempfile::tempdir().unwrap();
        let mut pty = open_terminal(root.path(), &[mode], &[]);
        pty.wait_for(ready, Duration::from_secs(45));
        let prompt = "QUEUE-RESIZE-DRAFT";
        pty.type_text(prompt);
        pty.wait_for(prompt, Duration::from_secs(5));
        let old_output_end = pty.raw.len();

        let size = PtySize {
            rows: 32,
            cols: 90,
            pixel_width: 0,
            pixel_height: 0,
        };
        pty.master.resize(size).unwrap();
        pty.parser.set_size(size.rows, size.cols);
        let deadline = Instant::now() + Duration::from_secs(8);
        while !pty.raw[old_output_end..]
            .windows(resize_sequence.len())
            .any(|bytes| bytes == resize_sequence)
        {
            pty.pump(Duration::from_millis(40));
            assert!(
                Instant::now() < deadline,
                "{mode} did not resize\n{}",
                pty.screen()
            );
        }

        pty.enter();
        pty.wait_for(&format!("{prompt}-DONE"), Duration::from_secs(25));
        pty.type_text("/quit");
        pty.pump(Duration::from_millis(100));
        pty.enter();
        assert!(wait_for_exit(&mut pty, Duration::from_secs(10)).success());
    }
}

#[test]
fn terminal_lifecycle_minimal_retries_a_missing_resize_cursor_reply() {
    let root = tempfile::tempdir().unwrap();
    let mut pty = open_terminal(root.path(), &["--minimal"], &[]);
    send_turn(&mut pty, "QUEUE-BEFORE-RESIZE-FAILURE");
    let draft = "QUEUE-RESIZE-RETRY-DRAFT";
    pty.type_text(draft);
    pty.wait_for(draft, Duration::from_secs(5));
    let before_resize = pty.raw.len();
    pty.cpr_replied_through = None;
    pty.master
        .resize(PtySize {
            rows: 32,
            cols: 90,
            pixel_width: 0,
            pixel_height: 0,
        })
        .unwrap();
    pty.pump(Duration::from_millis(275));
    assert!(
        pty.raw[before_resize..]
            .windows(4)
            .any(|bytes| bytes == b"\x1b[6n"),
        "resize did not ask for the cursor position\n{}",
        pty.screen()
    );
    assert!(pty.child.try_wait().unwrap().is_none());
    pty.cpr_replied_through = Some(pty.raw.len());
    pty.enter();
    pty.wait_for(&format!("{draft}-DONE"), Duration::from_secs(25));
    pty.wait_for("ctrl+o transcript", Duration::from_secs(5));
    pty.type_text("/quit");
    pty.wait_for("/quit", Duration::from_secs(5));
    pty.enter();
    assert!(wait_for_exit(&mut pty, Duration::from_secs(10)).success());
}

#[test]
fn terminal_lifecycle_refuses_dumb_terminal_before_entering_raw_ui() {
    let root = tempfile::tempdir().unwrap();
    let mut pty = open_terminal(root.path(), &["--fullscreen"], &[("TERM", "dumb")]);
    pty.wait_for(
        "requires a terminal with cursor controls",
        Duration::from_secs(15),
    );
    assert!(!wait_for_exit(&mut pty, Duration::from_secs(10)).success());
    for sequence in [b"\x1b[?1049h", b"\x1b[?2004h"] {
        assert!(!pty
            .raw
            .windows(sequence.len())
            .any(|bytes| bytes == sequence));
    }
}

#[test]
fn terminal_lifecycle_exports_history_to_a_file_and_keeps_the_session_active() {
    let root = tempfile::tempdir().unwrap();
    let mut pty = open_terminal(root.path(), &["--fullscreen"], &[]);
    let marker = "QUEUE-EXPORTED-HISTORY";
    pty.wait_for_frame(Duration::from_secs(45));
    pty.type_text(marker);
    pty.wait_for(marker, Duration::from_secs(5));
    pty.enter();
    pty.wait_for(&format!("{marker}-DONE"), Duration::from_secs(25));

    let workspace = root.path().join("workspace");
    let output = workspace.join("history.md");
    std::fs::write(&output, "previous export").unwrap();
    pty.type_text("/export history.md");
    pty.wait_for("/export history.md", Duration::from_secs(5));
    pty.enter();
    pty.wait_for("Conversation exported to", Duration::from_secs(10));
    assert_eq!(
        std::fs::read_to_string(&output).unwrap(),
        format!("## User\n\n{marker}\n\n## Assistant\n\n{marker}-DONE")
    );

    let directory = workspace.join("export-directory");
    std::fs::create_dir(&directory).unwrap();
    std::fs::write(directory.join("keep"), "existing contents").unwrap();
    pty.type_text("/export export-directory");
    pty.wait_for("/export export-directory", Duration::from_secs(5));
    pty.enter();
    pty.wait_for("Failed to write transcript", Duration::from_secs(10));
    assert_eq!(
        std::fs::read_to_string(directory.join("keep")).unwrap(),
        "existing contents"
    );
    pty.type_text("/quit");
    pty.wait_for("/quit", Duration::from_secs(5));
    pty.enter();
    assert!(wait_for_exit(&mut pty, Duration::from_secs(10)).success());
}

#[test]
fn terminal_lifecycle_pager_opens_quoted_command_and_removes_private_transcript() {
    let root = tempfile::tempdir().unwrap();
    let pager = root.path().join("pager café");
    let receipt = root.path().join("pager-receipt");
    std::fs::write(
        &pager,
        "#!/bin/sh\n[ \"$1\" = \"has spaces\" ] || exit 14\nprintf '%s\\n' \"$2\" > \"$ASTER_TUI_PAGER_RECEIPT\"\n/bin/cat \"$2\" >> \"$ASTER_TUI_PAGER_RECEIPT\"\n",
    )
    .unwrap();
    std::fs::set_permissions(&pager, std::fs::Permissions::from_mode(0o700)).unwrap();
    let command = format!("\"{}\" \"has spaces\"", pager.display());
    let mut pty = open_terminal(
        root.path(),
        &["--minimal"],
        &[
            ("PAGER", command.as_str()),
            ("ASTER_TUI_PAGER_RECEIPT", receipt.to_str().unwrap()),
        ],
    );
    let prompt = "QUEUE-PAGER-HANDOFF";
    send_turn(&mut pty, prompt);
    pty.write_bytes(b"\x0f");
    let deadline = Instant::now() + Duration::from_secs(10);
    let expected_reply = format!("{prompt}-DONE");
    let transcript_path = loop {
        pty.pump(Duration::from_millis(40));
        if let Ok(contents) = std::fs::read_to_string(&receipt) {
            if let Some((path, _)) = contents.split_once('\n').filter(|(path, transcript)| {
                transcript.contains(&expected_reply) && !Path::new(path).exists()
            }) {
                break PathBuf::from(path);
            }
        }
        assert!(
            Instant::now() < deadline,
            "pager did not complete\n{}",
            pty.screen()
        );
    };
    assert!(transcript_path.starts_with(root.path()));
    pty.type_text("/quit");
    pty.pump(Duration::from_millis(100));
    pty.enter();
    assert!(wait_for_exit(&mut pty, Duration::from_secs(10)).success());
}

#[test]
fn terminal_lifecycle_missing_pager_reports_error_and_keeps_tui_active() {
    let root = tempfile::tempdir().unwrap();
    let missing = root.path().join("missing-pager");
    let mut pty = open_terminal(
        root.path(),
        &["--minimal"],
        &[("PAGER", missing.to_str().unwrap())],
    );
    send_turn(&mut pty, "QUEUE-PAGER-MISSING");
    pty.write_bytes(b"\x0f");
    pty.wait_for("Could not open transcript", Duration::from_secs(10));
    pty.type_text("/quit");
    pty.pump(Duration::from_millis(100));
    pty.enter();
    assert!(wait_for_exit(&mut pty, Duration::from_secs(10)).success());
}

#[test]
fn terminal_lifecycle_sigterm_interrupts_the_foreground_editor() {
    let root = tempfile::tempdir().unwrap();
    let editor = root.path().join("editor");
    let started = root.path().join("editor-pid");
    std::fs::write(
        &editor,
        "#!/bin/sh\nprintf '%s\\n' \"$$\" > \"$ASTER_TUI_EDITOR_PID\"\nexec /bin/sleep 30\n",
    )
    .unwrap();
    std::fs::set_permissions(&editor, std::fs::Permissions::from_mode(0o700)).unwrap();
    let mut pty = open_terminal(
        root.path(),
        &["--minimal"],
        &[
            ("EDITOR", editor.to_str().unwrap()),
            ("ASTER_TUI_EDITOR_PID", started.to_str().unwrap()),
        ],
    );
    send_turn(&mut pty, "QUEUE-EDITOR-HANDOFF");
    pty.type_text("editor draft");
    pty.wait_for("editor draft", Duration::from_secs(5));
    pty.write_bytes(b"\x07");
    let deadline = Instant::now() + Duration::from_secs(10);
    let editor_pid = loop {
        pty.pump(Duration::from_millis(40));
        if let Some(pid) = std::fs::read_to_string(&started)
            .ok()
            .and_then(|contents| contents.trim().parse::<u32>().ok())
        {
            break pid.to_string();
        }
        assert!(
            Instant::now() < deadline,
            "editor did not start\n{}",
            pty.screen()
        );
    };
    let tui_pid = pty.child.process_id().unwrap().to_string();
    assert!(std::process::Command::new("/bin/kill")
        .args(["-TERM", &tui_pid])
        .status()
        .unwrap()
        .success());
    wait_for_exit(&mut pty, Duration::from_secs(8));
    assert!(
        !std::process::Command::new("/bin/kill")
            .args(["-0", &editor_pid])
            .stderr(Stdio::null())
            .status()
            .unwrap()
            .success(),
        "foreground editor outlived Aster",
    );

    let mut resumed = open_terminal(root.path(), &["--minimal", "--continue"], &[]);
    resumed.wait_for("editor draft", Duration::from_secs(25));
    resumed.write_bytes(b"\x15");
    resumed.type_text("/quit");
    resumed.pump(Duration::from_millis(100));
    resumed.enter();
    assert!(wait_for_exit(&mut resumed, Duration::from_secs(10)).success());
}
