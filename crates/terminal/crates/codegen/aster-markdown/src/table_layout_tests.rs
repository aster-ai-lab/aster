use crate::{MarkdownBuffers, render_markdown_ratatui_with_buffers_width, style::test_style};

const TABLE: &str = "|名称|状态|版本|平台|成功|失败|耗时|备注|\n|---|---|---|---|---:|---:|---:|---|\n|Aster|通过|0.5.18|macOS|109|0|2.1s|[已复核](https://example.org)|\n|Beta|等待|1|Linux|2|1|1s|待定|\n";

#[test]
fn narrow_table_preserves_every_field_and_link_in_reading_order() {
    for width in [18, 30, 40] {
        let (out, _) = render_markdown_ratatui_with_buffers_width(
            TABLE,
            test_style::STYLE,
            true,
            &mut MarkdownBuffers::new(),
            None,
            Some(width),
        );
        assert!(out.lines.iter().all(|line| line.width() <= width));
        let text = out
            .lines
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
            .join("\n");
        let mut tail = text.as_str();
        for field in [
            "名称",
            "Aster",
            "状态",
            "通过",
            "版本",
            "0.5.18",
            "平台",
            "macOS",
            "成功",
            "109",
            "失败",
            "0",
            "耗时",
            "2.1s",
            "备注",
            "已复核",
            "Beta",
            "待定",
        ] {
            tail = tail
                .split_once(field)
                .unwrap_or_else(|| panic!("missing {field} in {text}"))
                .1;
        }
        let link = out.hyperlinks.first().expect("link retained");
        assert!(
            out.lines
                .get(link.line_index)
                .unwrap()
                .to_string()
                .contains("已复核")
        );
        assert_eq!(link.column_range.len(), 6);
        assert!(out.tables.is_empty());
    }
}

#[test]
fn wide_table_retains_copy_metadata() {
    let (out, _) = render_markdown_ratatui_with_buffers_width(
        TABLE,
        test_style::STYLE,
        true,
        &mut MarkdownBuffers::new(),
        None,
        Some(100),
    );
    let table = out.tables.first().unwrap();
    assert_eq!(table.n_cols, 8);
    assert_eq!(table.cells.len(), 24);
    assert_eq!(table.cells.get(15).unwrap().text, "已复核");
}

#[test]
fn resize_reflows_streamed_table_and_invalidates_grid_copy() {
    let mut renderer = crate::StreamingMarkdownRenderer::new(test_style::STYLE, true);
    renderer.set_max_table_width(Some(100));
    for line in TABLE.split_inclusive('\n') {
        renderer.push_and_render(line, None);
    }
    assert_eq!(renderer.finish(None).tables.len(), 1);
    renderer.set_max_table_width(Some(30));
    renderer.render(None);
    let narrow = renderer.view();
    assert!(narrow.tables.is_empty());
    assert!(
        narrow
            .lines
            .iter()
            .any(|line| line.to_string().contains("备注: 已复核"))
    );
    renderer.set_max_table_width(Some(100));
    renderer.render(None);
    assert_eq!(renderer.view().tables.len(), 1);
}

#[test]
fn short_headers_stay_intact_beside_a_long_identifier() {
    let md = "| 模块 | 描述 | 测试 |\n|---|---|---:|\n| 核心 | 这里有一段需要在窄屏中换行并完整显示的中文说明 | 23 |\n| 终端 | `VeryLongUnbrokenIdentifierWithoutAnySpaces` | 105 |\n";
    let (out, _) = render_markdown_ratatui_with_buffers_width(
        md,
        test_style::STYLE,
        true,
        &mut MarkdownBuffers::new(),
        None,
        Some(62),
    );
    assert!(
        out.lines
            .iter()
            .any(|line| line.to_string().contains("测试"))
    );
}

#[test]
fn quoted_narrow_records_include_rails_in_width_and_click_positions() {
    let quoted = TABLE
        .lines()
        .map(|s| format!("> {s}\n"))
        .collect::<String>();
    for width in [18, 30, 40] {
        let (out, _) = render_markdown_ratatui_with_buffers_width(
            &quoted,
            test_style::STYLE,
            true,
            &mut MarkdownBuffers::new(),
            None,
            Some(width),
        );
        for line in &out.lines {
            assert!(line.width() <= width, "{width}: {line:?}");
            assert!(line.to_string().starts_with("│ "), "{line:?}");
        }
        let link = out
            .hyperlinks
            .iter()
            .find(|link| link.url == "https://example.org")
            .unwrap();
        let line = out.lines[link.line_index].to_string();
        let (before, _) = line.split_once("已复核").unwrap();
        assert_eq!(
            link.column_range.start,
            unicode_width::UnicodeWidthStr::width(before)
        );
    }
}

#[test]
fn compact_grid_keeps_headings_and_link_columns() {
    let source = "| Default | Left | Center | Right |\n| --- | :--- | :---: | ---: |\n| 甲 | [文](https://example.org) | 中文 | 9 |";
    for width in [27, 30, 34, 35, 80] {
        let (out, _) = render_markdown_ratatui_with_buffers_width(
            source,
            test_style::STYLE,
            true,
            &mut MarkdownBuffers::new(),
            None,
            Some(width),
        );
        let header = if width < 35 {
            "│Default│Left│Center│Right│"
        } else {
            "│ Default │ Left │ Center │ Right │"
        };
        assert!(
            out.lines.iter().any(|line| line.to_string() == header),
            "{:?}",
            out.lines
        );
        assert!(out.lines.iter().all(|line| line.width() <= width));
        let link = out.hyperlinks.first().expect("link");
        assert_eq!(link.column_range, if width < 35 { 9..11 } else { 12..14 });
        assert_eq!(out.tables.len(), 1);
    }
}

#[test]
fn narrow_english_fields_keep_words_and_link_coordinates() {
    for prefix in ["", "> ", "> > "] {
        let source = format!(
            "{prefix}|Name|Value|Count|Status|\n{prefix}|---|---|---|---|\n{prefix}|[Link](/docs)|1|2|waiting for confirmation|"
        );
        let (out, _) = render_markdown_ratatui_with_buffers_width(
            &source,
            test_style::STYLE,
            true,
            &mut MarkdownBuffers::new(),
            None,
            Some(19),
        );
        assert!(out.tables.is_empty());
        assert!(out.lines.iter().all(|line| line.width() <= 19));
        let link = out.hyperlinks.first().expect("record link");
        let text = out.lines[link.line_index].to_string();
        let (before, _) = text.split_once("Link").expect("intact label");
        assert!(before.ends_with("Name: "));
        let start = unicode_width::UnicodeWidthStr::width(before);
        assert_eq!(link.column_range, start..start + 4);
        assert!(
            out.lines
                .iter()
                .any(|line| line.to_string().contains("confirmation"))
        );
    }
}

#[test]
fn hard_wrapped_table_words_avoid_a_single_trailing_letter() {
    for (word, width) in [("confirmation", 11), ("ábcdefg", 6), ("abcdefghijklm", 4)] {
        let (pieces, _) = crate::parse::MarkdownParser::wrap_cell_text_joins(word, width);
        assert_eq!(pieces.concat(), word);
        assert!(
            pieces
                .iter()
                .all(|part| (2..=width)
                    .contains(&unicode_width::UnicodeWidthStr::width(part.as_str()))),
            "{pieces:?}"
        );
    }
}

#[test]
fn narrow_grid_shares_two_header_lines_before_growing_long_values() {
    let md = "|Alpha|Bravo|Ident|DeptName|RoleName|Amount|\n|---|---|---|---|---|---|\n|LongalphaToken|TokenTwo|ID-AA1001|EngineeringOps|ManagerRole|$145,000|";
    for width in [30, 31, 32, 40] {
        let (out, _) = render_markdown_ratatui_with_buffers_width(
            md,
            test_style::STYLE,
            true,
            &mut MarkdownBuffers::new(),
            None,
            Some(width),
        );
        let separator = out
            .lines
            .iter()
            .position(|row| row.to_string().starts_with('├'));
        assert_eq!(separator, Some(3), "width {width}");
    }
}

#[test]
fn exact_width_emoji_and_text_share_a_row_without_losing_link_or_forced_break() {
    let source = "|Status|\n|---|\n|[👩‍🚀完成](/docs)|\n|ok<br>go|";
    let (out, _) = render_markdown_ratatui_with_buffers_width(
        source,
        test_style::STYLE,
        true,
        &mut MarkdownBuffers::new(),
        None,
        Some(32),
    );
    let link = out.hyperlinks.first().expect("emoji link");
    assert_eq!(out.hyperlinks.len(), 1);
    assert_eq!(link.column_range, 2..8);
    assert_eq!(out.lines[link.line_index].to_string(), "│ 👩‍🚀完成 │");
    let rows = out
        .lines
        .iter()
        .map(ToString::to_string)
        .collect::<Vec<_>>();
    assert!(
        rows.windows(2)
            .any(|pair| pair == ["│ ok     │", "│ go     │"])
    );
}

#[test]
fn list_tables_share_the_marker_row_and_keep_link_columns() {
    for (opening, continuation, first, rest) in [
        ("- ", "  ", "• ", "  "),
        ("10. ", "    ", "10. ", "    "),
        ("> - ", ">   ", "│ • ", "│   "),
        ("- > ", "  > ", "• │ ", "  │ "),
        ("> - > ", ">   > ", "│ • │ ", "│   │ "),
        ("- [x] ", "  ", "• [x] ", "      "),
    ] {
        let source = format!(
            "{opening}| A | B |\n{continuation}|---|---|\n{continuation}| [链接](url) | Next |"
        );
        for width in [18, 40] {
            let (out, _) = render_markdown_ratatui_with_buffers_width(
                &source,
                test_style::STYLE,
                true,
                &mut MarkdownBuffers::new(),
                None,
                Some(width),
            );
            let rows: Vec<_> = out.lines.iter().map(ToString::to_string).collect();
            assert!(
                rows[0].starts_with(first) && !rows[0][first.len()..].trim().is_empty(),
                "{rows:?}"
            );
            assert!(
                rows[1..].iter().all(|row| row.starts_with(rest)),
                "{rows:?}"
            );
            assert!(
                out.lines.iter().all(|line| line.width() <= width),
                "{rows:?}"
            );
            let mut label = String::new();
            for link in &out.hyperlinks {
                assert_eq!(link.url, "url");
                let row = &rows[link.line_index];
                let start = row.find(['链', '接']).unwrap();
                let col = unicode_width::UnicodeWidthStr::width(&row[..start]);
                let part = row[start..].split([' ', '│']).next().unwrap();
                assert_eq!(
                    link.column_range,
                    col..col + unicode_width::UnicodeWidthStr::width(part)
                );
                label.push_str(part);
            }
            assert_eq!(label, "链接");
            if width == 40 {
                assert_eq!(out.tables[0].line_index, 0);
                assert_eq!(out.line_source_map, [0, 0, 1, 2, 2]);
            }
        }
    }
}

#[test]
fn table_after_list_prose_has_no_extra_indent_only_row() {
    for (lead, indent, rendered) in [
        ("- one\n\n", "  ", "  "),
        ("> - one\n>\n", ">   ", "│   "),
        ("- one\n\n", "  > ", "  │ "),
    ] {
        let source = format!("{lead}{indent}| A | B |\n{indent}|---|---|\n{indent}| x | y |");
        let mut stream = crate::StreamingMarkdownRenderer::new(test_style::STYLE, true);
        for line in source.split_inclusive('\n') {
            stream.push_and_render(line, None);
        }
        let out = stream.finish(None);
        assert_eq!(out.tables[0].line_index, 2);
        assert!(
            out.lines[2..]
                .iter()
                .all(|row| row.to_string().starts_with(rendered))
        );
        assert_eq!(out.line_source_map[2], 2);
    }
}

#[test]
fn narrow_grid_uses_gutters_before_splitting_short_values() {
    let source = "> - > | A | B |\n>   > |---|---|\n>   > | [链接](url) | Next |";
    for width in [16, 17, 18, 19, 20] {
        let (out, _) = render_markdown_ratatui_with_buffers_width(
            source,
            test_style::STYLE,
            true,
            &mut MarkdownBuffers::new(),
            None,
            Some(width),
        );
        let rows: Vec<_> = out.lines.iter().map(ToString::to_string).collect();
        assert!(
            out.lines.iter().all(|line| line.width() <= width),
            "{rows:?}"
        );
        assert!(rows.iter().any(|row| row.contains("Next")), "{rows:?}");
        assert_eq!(out.hyperlinks.len(), 1);
        let link = &out.hyperlinks[0];
        let (before, _) = rows[link.line_index].split_once("链接").unwrap();
        let start = unicode_width::UnicodeWidthStr::width(before);
        assert_eq!(link.column_range, start..start + 4);
    }
}
