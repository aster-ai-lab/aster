use super::MarkdownContent;
use crate::scrollback::types::derive_selection_text;

#[test]
fn list_wrap_keeps_labels_and_copy_columns() {
    for (source, prefix) in [
        ("- [文档](https://example.org/long/path)", "  "),
        ("12) one two three four five six seven", "    "),
        ("- [x] one two three four five six seven", "      "),
        ("> - one two three four five six seven", "│   "),
    ] {
        let md = MarkdownContent::new(source);
        let wide = md.output(100);
        let narrow = md.output(16);
        assert!(narrow.lines.len() > 1);
        let mut copied = String::new();
        for (index, line) in narrow.lines.iter().enumerate() {
            if index > 0 {
                assert!(
                    line.content.to_string().starts_with(prefix),
                    "{source}: {:?}",
                    wide.lines[0].content.spans
                );
                assert_eq!(line.indent_width, prefix.chars().count());
                copied.push_str(line.joiner.as_deref().expect("wrapped row"));
            }
            copied.push_str(&derive_selection_text(line));
        }
        assert_eq!(copied, derive_selection_text(&wide.lines[0]));
    }
}

#[test]
fn wrap_indent_is_pretty_only_and_yields_to_narrow_windows() {
    let mut md = MarkdownContent::new("123456789. 中文示例 test more words");
    let narrow = md.output(11);
    assert!(narrow.lines.iter().all(|l| l.indent_width == 0));
    md.set_raw_mode(true);
    assert!(md.output(16).lines.iter().all(|l| l.indent_width == 0));
    md.set_raw_mode(false);
    assert!(
        md.output(24)
            .lines
            .iter()
            .skip(1)
            .any(|l| l.indent_width == 11)
    );
    for src in [
        "plain words that wrap",
        "1\\. literal long words",
        "• uncoded long prose",
    ] {
        assert!(
            MarkdownContent::new(src)
                .output(10)
                .lines
                .iter()
                .all(|l| l.indent_width == 0)
        );
    }
}

#[test]
fn wrapping_a_source_continuation_keeps_its_body_column() {
    let md = MarkdownContent::new("> - first\n> [文档](https://example.org/path/to/guide)");
    let wide = md.output(100);
    let narrow = md.output(18);
    assert!(narrow.lines.len() >= 3);
    let mut copied = String::new();
    for line in narrow.lines.iter().skip(1) {
        assert!(line.content.to_string().starts_with("│   "));
        if let Some(joiner) = &line.joiner {
            assert_eq!(line.indent_width, 4);
            copied.push_str(joiner);
        }
        copied.push_str(&derive_selection_text(line));
    }
    assert_eq!(copied, derive_selection_text(&wide.lines[1]));
}

#[test]
fn code_card_padding_stays_inside_quote_rails() {
    let _theme = crate::theme::cache::pin_theme();
    for (source, rail) in [("> ", "│ "), ("> > ", "│ │ "), ("  > ", "  │ ")] {
        let md = MarkdownContent::new(format!(
            "{source}```sh\n{source}echo │ test\n{source}echo 2\n{source}```"
        ));
        let out = md.output(48);
        let idx = out
            .lines
            .iter()
            .position(|row| row.content.to_string().contains("echo │ test"))
            .unwrap();
        for (row, body) in
            out.lines[idx - 1..=idx + 2]
                .iter()
                .zip(["", "echo │ test", "echo 2", ""])
        {
            let expected = if body.is_empty() {
                rail.to_string()
            } else {
                format!("{rail}  {body}")
            };
            assert_eq!(row.content.to_string(), expected);
            assert_eq!(derive_selection_text(row), body);
        }
    }
}

#[test]
fn long_first_word_starts_on_the_marker_row() {
    for prefix in ["- ", "> ", "> - ", "- [x] ", "12. "] {
        let md = MarkdownContent::new(format!("{prefix}ABCDEFGHIJKLMNOPQRSTUVWXYZ"));
        let wide = md.output(80);
        let narrow = md.output(16);
        let mut copied = String::new();
        assert!(
            narrow.lines[0].content.to_string().contains("ABC"),
            "{prefix}"
        );
        for line in &narrow.lines {
            assert!(line.content.width() <= 16);
            copied.push_str(line.joiner.as_deref().unwrap_or_default());
            copied.push_str(&derive_selection_text(line));
        }
        assert_eq!(copied, derive_selection_text(&wide.lines[0]));
    }
}

#[test]
fn narrow_fences_keep_every_code_character_inside_the_card() {
    let _theme = crate::theme::cache::pin_theme();
    let code = "    println!(\"你好\");";
    let md = MarkdownContent::new(format!("```rust\n{code}\n```"));
    for width in 6..=30 {
        let out = md.output(width);
        let mut copied = String::new();
        for row in &out.lines {
            assert!(
                row.content.width() <= width,
                "{width}: {:?}",
                row.content.to_string()
            );
            copied.push_str(row.joiner.as_deref().unwrap_or_default());
            copied.push_str(&derive_selection_text(row));
        }
        assert_eq!(copied, code, "width {width}");
    }
}

#[test]
fn list_opening_a_quoted_fence_keeps_one_card() {
    let _theme = crate::theme::cache::pin_theme();
    let md = MarkdownContent::new("10. > ~~~rust\n    > Start\n    >   Next\n    > ~~~");
    for width in [60, 16] {
        let out = md.output(width);
        let rows: Vec<_> = out
            .lines
            .iter()
            .filter(|l| l.background.is_some())
            .collect();
        let text: Vec<_> = rows.iter().map(|l| l.content.to_string()).collect();
        assert_eq!(rows.len(), 4, "{text:?}");
        assert!(text.iter().all(|l| l.find('│') == Some(4)), "{text:?}");
        assert_eq!(text.iter().filter(|l| l.contains("10.")).count(), 1);
        assert_eq!(derive_selection_text(rows[1]), "Start");
        assert_eq!(derive_selection_text(rows[2]), "  Next");
    }
}

#[test]
fn wrapped_list_fence_keeps_one_marker_and_literal_code() {
    let _theme = crate::theme::cache::pin_theme();
    let code = "value_with_a_long_name │ 1. literal";
    let md = MarkdownContent::new(format!("- > ~~~rust\n  > {code}\n  > ~~~"));
    for width in [12, 16, 30] {
        let out = md.output(width);
        let mut copied = String::new();
        for (i, row) in out.lines.iter().enumerate() {
            let text = row.content.to_string();
            assert!(row.content.width() <= width, "{width}: {text:?}");
            let prefix = if i == 1 { "• │ " } else { "  │ " };
            assert!(text.starts_with(prefix), "{width}: {text:?}");
            copied.push_str(row.joiner.as_deref().unwrap_or_default());
            copied.push_str(&derive_selection_text(row));
        }
        assert_eq!(copied, code, "width {width}");
    }
}

#[test]
fn nested_list_wrap_repeats_all_rails_without_copying_padding() {
    let _theme = crate::theme::cache::pin_theme();
    for (marker, indent) in [
        ("10. 10. 10. ", "            "),
        ("- > - ", "  │   "),
        ("> - > ", "│   │ "),
        ("- - [x] ", "        "),
    ] {
        let md = MarkdownContent::new(format!("{marker}Start [链接](https://a.org/long/path)"));
        let wide = md.output(100);
        let mut copied = String::new();
        let narrow = md.output(24);
        assert!(narrow.lines.len() > 1);
        for (i, line) in narrow.lines.iter().enumerate() {
            if i > 0 {
                assert!(
                    line.content.to_string().starts_with(indent),
                    "{marker}: {:?}",
                    line.content
                );
                assert_eq!(line.indent_width, indent.chars().count());
                copied.push_str(line.joiner.as_deref().expect("wrapped continuation"));
            }
            copied.push_str(&derive_selection_text(line));
        }
        assert_eq!(copied, derive_selection_text(&wide.lines[0]));
    }
}
