use super::*;
use crate::scrollback::types::line_plain_text;

fn context(mode: DisplayMode) -> BlockContext {
    BlockContext {
        width: 80,
        mode,
        is_running: false,
        raw: false,
        max_lines: None,
        appearance: Default::default(),
        is_selected: false,
        cwd: None,
    }
}

fn rendered(block: &OtherToolCallBlock, mode: DisplayMode) -> String {
    block
        .output(&context(mode))
        .lines
        .iter()
        .map(|line| line_plain_text(&line.content))
        .collect::<Vec<_>>()
        .join("\n")
}

#[test]
fn failed_call_expands_to_its_error() {
    let block = OtherToolCallBlock::new("computer_use__computer_apps", "")
        .with_error("the helper did not answer within 15s");
    assert!(block.is_foldable(), "a failure has a body to show");
    let expanded = rendered(&block, DisplayMode::Expanded);
    assert!(
        expanded.contains("the helper did not answer within 15s"),
        "{expanded}"
    );
    assert!(!rendered(&block, DisplayMode::Collapsed).contains("did not answer"));
}

#[test]
fn success_without_output_stays_unfoldable() {
    assert!(!OtherToolCallBlock::new("tool", "done").is_foldable());
}

#[test]
fn collapsed_summary_fits_exact_unicode_cell_budget() {
    let block = OtherToolCallBlock::new("Tool", "状态👩‍💻");
    let theme = Theme::current();
    let line = block.collapsed_line(&theme, false, Some(12));
    assert_eq!(line_plain_text(&line), "Tool  状态👩‍💻");
    assert_eq!(
        line_plain_text(&block.collapsed_line(&theme, false, Some(11))),
        "Tool"
    );
}

#[test]
fn media_path_displays_the_decoded_filename_and_keeps_the_open_target() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("字幕%20👩‍💻.mp4");
    std::fs::write(&path, []).unwrap();
    let block = OtherToolCallBlock::new("video_gen", "").with_media_ref(&path, true);
    let mut ctx = context(DisplayMode::Collapsed);
    let filename = "字幕 👩‍💻.mp4";
    ctx.width = (ctx.bullet_indent() + filename.width()) as u16;
    let rendered = block.output(&ctx);
    assert_eq!(line_plain_text(&rendered.lines[1].content), filename);
    assert_eq!(block.media_ref_path().as_ref(), Some(&path));
}
