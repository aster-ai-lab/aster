use crate::{MarkdownBuffers, render_markdown_ratatui_with_buffers_width, style::test_style};

fn render(input: &str, pretty: bool) -> String {
    let (out, _) = render_markdown_ratatui_with_buffers_width(
        input,
        test_style::STYLE,
        pretty,
        &mut MarkdownBuffers::new(),
        None,
        Some(80),
    );
    out.lines
        .iter()
        .map(ToString::to_string)
        .collect::<Vec<_>>()
        .join("\n")
}

#[test]
fn nested_link_formatting() {
    let source = "[**主页** *a* `b`](url) ![图](pic)";
    assert_eq!(render(source, true), "主页 a b (url) 图 (pic)");
    assert_eq!(render(source, false), source);
}

#[test]
fn prose_escapes() {
    let source = r"\*星号\* \&amp; &amp; \\path C:\file `\*`";
    assert_eq!(render(source, true), r"*星号* &amp; & \path C:\file \*");
    assert_eq!(render(source, false), source);
}

#[test]
fn quoted_fence() {
    let source = "> 运行\n>\n> ```sh\n> echo x\n> echo y\n> ```\n\n结束";
    assert_eq!(
        render(source, true),
        "│ 运行\n│\n│ echo x\n│ echo y\n\n结束"
    );
    assert_eq!(render(source, false), source);
}

#[test]
fn highlighted_nested_fence_keeps_both_rails_while_streaming() {
    let syntect = crate::syntax::test_syntect();
    let mut stream = crate::StreamingMarkdownRenderer::new(test_style::STYLE, true);
    for chunk in ["> > ~~~sh\n> > echo A\n> > echo B\n", "> > ~~~"] {
        stream.push_and_render(chunk, Some(syntect));
        let lines: Vec<_> = stream
            .view()
            .lines
            .iter()
            .map(ToString::to_string)
            .collect();
        assert_eq!(
            lines
                .iter()
                .filter(|l| l.contains("echo"))
                .collect::<Vec<_>>(),
            ["│ │ echo A", "│ │ echo B"],
            "{lines:?}"
        );
    }
}

#[test]
fn heading_delimiters_are_not_part_of_the_pretty_title() {
    for (source, expected) in [
        (
            "第一章\n===\n\n下一节\n---\n\n正文",
            "第一章\n\n下一节\n\n正文",
        ),
        ("## Title ##\n\n正文", "Title\n\n正文"),
        ("## C#", "C#"),
        ("# ###", ""),
        ("> 标题\n> ===\n> 内容", "│ 标题\n│ 内容"),
        ("标题\n---", "标题"),
    ] {
        assert_eq!(render(source, true), expected, "{source:?}");
        assert_eq!(render(source, false), source, "{source:?}");
    }
}

#[test]
fn references_preserve_destinations_and_do_not_expand_repeated_urls() {
    let source = "[**甲**][a] · [乙][] · [丙] · [未定义]\n\n[a]: /a\n[乙]: /b\n[丙]: /c";
    let expected = "甲 · 乙 · 丙 · [未定义]\n\na → /a\n乙 → /b\n丙 → /c";
    assert_eq!(render(source, true), expected);
    assert_eq!(render(source, false), source);
    let mut stream = crate::StreamingMarkdownRenderer::new(test_style::STYLE, true);
    for chunk in source.split_inclusive('\n') {
        stream.push_and_render(chunk, None);
    }
    let out = stream.finish_into_output(None);
    assert_eq!(
        out.lines
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
            .join("\n"),
        expected
    );
    for (col, dest) in [(0, "/a"), (5, "/b"), (10, "/c")] {
        assert!(
            out.hyperlinks.iter().any(|link| link.line_index == 0
                && link.url == dest
                && link.column_range.contains(&col)),
            "{:#?}",
            out.hyperlinks
        );
    }
}

#[test]
fn quoted_tables_keep_rails_and_link_columns() {
    let source = "> > | Name |\n> > | --- |\n> > | [link](/url) |\n\nend";
    assert_eq!(render(source, false), source);
    let (out, _) = render_markdown_ratatui_with_buffers_width(
        source,
        test_style::STYLE,
        true,
        &mut MarkdownBuffers::new(),
        None,
        Some(16),
    );
    let lines: Vec<_> = out.lines.iter().map(ToString::to_string).collect();
    assert!(
        lines[..5]
            .iter()
            .all(|line| line.starts_with("│ │ ") && line.trim() != "│ │"),
        "{lines:?}"
    );
    assert_eq!(lines[5..], ["", "end"]);
    assert_eq!(out.hyperlinks[0].line_index, 3);
    assert_eq!(out.hyperlinks[0].column_range, 6..10);
}

#[test]
fn footnotes_are_not_links_to_the_definition_body() {
    let source = "正文[^注] 和重复[^注]。\n\n[^注]: 说明";
    assert_eq!(aster_markdown_core::analyze(source).stats.links, 0);
    assert_eq!(render(source, false), source);
    let mut stream = crate::StreamingMarkdownRenderer::new(test_style::STYLE, true);
    for ch in source.chars() {
        stream.push_and_render(ch.encode_utf8(&mut [0; 4]), None);
    }
    let out = stream.finish_into_output(None);
    assert!(out.hyperlinks.is_empty(), "{:?}", out.hyperlinks);
    let lines: Vec<_> = out.lines.iter().map(ToString::to_string).collect();
    assert_eq!(lines, ["正文[注] 和重复[注]。", "", "[注]: 说明"]);
    assert_eq!(render(source, true), lines.join("\n"));
}

#[test]
fn footnotes_preserve_real_links_and_literal_examples() {
    let source = "正文[^1] · [^missing] · `[^1]`\n\n[^1]: [手册](/guide) 与 **说明**";
    assert_eq!(render(source, false), source);
    let (out, _) = render_markdown_ratatui_with_buffers_width(
        source,
        test_style::STYLE,
        true,
        &mut MarkdownBuffers::new(),
        None,
        Some(48),
    );
    let lines: Vec<_> = out.lines.iter().map(ToString::to_string).collect();
    assert_eq!(
        lines,
        [
            "正文[1] · [^missing] · [^1]",
            "",
            "[1]: 手册 (/guide) 与 说明"
        ]
    );
    assert!(
        out.hyperlinks
            .iter()
            .any(|h| h.line_index == 2 && h.column_range.contains(&5))
    );
    assert!(out.hyperlinks.iter().all(|h| h.url == "/guide"));
}

#[test]
fn footnotes_survive_table_layout_and_quoted_definitions() {
    let source = "| 列 |\n|---|\n| 甲[^a] |\n\n[^a]: 内容";
    assert_eq!(render(source, false), source);
    let text = render(source, true);
    assert!(text.contains("甲[a]"), "{text}");
    assert!(text.ends_with("[a]: 内容"), "{text}");
    let quote = "> 甲[^a]\n>\n> [^a]: 内容";
    assert_eq!(render(quote, true), "│ 甲[a]\n│\n│ [a]: 内容");
}

#[test]
fn reference_destination_stays_beside_its_label_across_line_breaks() {
    for newline in ["\n", "\r\n"] {
        let source = format!(
            "[手册][id]{newline}{newline}[id]:  {newline}  https://example.org/ref{newline}  \"说明\"{newline}{newline}结尾"
        );
        let (out, _) = render_markdown_ratatui_with_buffers_width(
            &source,
            test_style::STYLE,
            true,
            &mut MarkdownBuffers::new(),
            None,
            Some(48),
        );
        let lines: Vec<_> = out.lines.iter().map(ToString::to_string).collect();
        assert_eq!(
            lines,
            [
                "手册",
                "",
                "id → https://example.org/ref",
                "  \"说明\"",
                "",
                "结尾"
            ]
        );
        assert_eq!(out.line_source_map.last(), Some(&6));
        assert!(out.hyperlinks.iter().any(|h| h.line_index == 2
            && h.column_range == (5..28)
            && h.url == "https://example.org/ref"));
        assert_eq!(render(&source, false), source.replace("\r\n", "\n"));
    }
}

#[test]
fn bracket_escapes_preserve_reference_labels_and_targets() {
    for (label, shown) in [(r"x\]:y", "x]:y"), (r"x\[y", "x[y"), (r"x\\", "x\\")] {
        let source = format!("[A][{label}]\n\n[{label}]: /path \"title]: note\"");
        let expected = format!("A\n\n{shown} → /path \"title]: note\"");
        assert_eq!(render(&source, true), expected);
        assert_eq!(render(&source, false), source);
        let mut stream = crate::StreamingMarkdownRenderer::new(test_style::STYLE, true);
        for c in source.chars() {
            stream.push_and_render(c.encode_utf8(&mut [0; 4]), None);
        }
        let out = stream.finish_into_output(None);
        let lines: Vec<_> = out.lines.iter().map(ToString::to_string).collect();
        assert_eq!(lines.join("\n"), expected);
        assert!(
            out.hyperlinks
                .iter()
                .any(|link| link.url == "/path" && link.line_index == 0)
        );
    }
}

#[test]
fn bracket_escapes_survive_math_normalization() {
    for input in [
        r"\[手册][id]",
        r"正文 \] 后文",
        "[x\\]:y]: /path",
        "\\[a]\n\n\\]",
        "\\[a]\r\n\r\n\\]",
        "> \\[a]\n>\n> \\]",
        r"\[a] 和 `\]`",
    ] {
        assert_eq!(crate::normalize_latex_delimiters(input), input);
    }
    assert_eq!(
        crate::normalize_latex_delimiters(r"\[a] 和 \[x^2\]"),
        r"\[a] 和 $$x^2$$"
    );
    assert_eq!(render(r"\[手册] 和代码", true), "[手册] 和代码");
    assert_eq!(render(r"正文 \] 后文", true), "正文 ] 后文");
    assert_eq!(
        crate::normalize_latex_delimiters("> \\[\n> x^2\n> \\]"),
        "> $$\n> x^2\n> $$"
    );
}

#[test]
fn bracket_escape_does_not_merge_list_items_into_an_equation() {
    let items = "- \\[示例]\n- 右括号 \\]";
    assert_eq!(crate::normalize_latex_delimiters(items), items);
    for (cut, _) in items.char_indices() {
        let (start, end) = items.split_at(cut);
        let mut stream = crate::LatexDelimiterNormalizer::new();
        assert_eq!(
            stream.push(start) + &stream.push(end) + &stream.finish(),
            items
        );
    }
    for formula in ["\\[\nx\n- y\n\\]", "\\[\\sqrt[3]\n{x}\\]"] {
        assert!(crate::normalize_latex_delimiters(formula).starts_with("$$"));
    }
}

#[test]
fn quoted_display_math_keeps_rails_without_a_spare_row() {
    for (src, expected) in [
        ("> \\[\n> x^2\n> \\]", "│   x²"),
        ("> > $$x^2$$", "│ │   x²"),
        (
            "> 前文\n>\n> $$x^2$$\n>\n> 后文",
            "│ 前文\n│\n│   x²\n│\n│ 后文",
        ),
        ("> 公式 $$x^2$$", "│ 公式\n│   x²"),
    ] {
        assert_eq!(render(src, true), expected);
        assert_eq!(render(src, false), crate::normalize_latex_delimiters(src));
        let mut stream = crate::StreamingMarkdownRenderer::new(test_style::STYLE, true);
        for ch in src.chars() {
            stream.push_and_render(ch.encode_utf8(&mut [0; 4]), None);
        }
        let out = stream.finish_into_output(None);
        let lines: Vec<_> = out.lines.iter().map(ToString::to_string).collect();
        assert_eq!(lines.join("\n"), expected);
    }
}

#[test]
fn aligned_list_formulas_keep_the_marker_and_first_row_together() {
    for (src, want) in [
        ("- $$x^2$$", "• x²"),
        ("* $$x^2$$", "• x²"),
        ("+ $$x^2$$", "• x²"),
        ("12. $$x^2$$", "12. x²"),
        ("3) $$x^2$$", "3) x²"),
        ("- [ ] $$x^2$$", "• [ ] x²"),
        ("> - [x] $$x^2$$", "│ • [x] x²"),
        ("- 前文 $$x^2$$", "• 前文\n  x²"),
        ("- 甲\n- $$x^2$$\n- 乙", "• 甲\n• x²\n• 乙"),
        ("- 父项\n  - $$x^2$$", "• 父项\n  • x²"),
        ("> > 12. $$x^2$$", "│ │ 12. x²"),
    ] {
        assert_eq!(render(src, true), want, "{src}");
        assert_eq!(render(src, false), src);
        let mut stream = crate::StreamingMarkdownRenderer::new(test_style::STYLE, true);
        for ch in src.chars() {
            stream.push_and_render(ch.encode_utf8(&mut [0; 4]), None);
        }
        let out = stream.finish_into_output(None);
        let lines: Vec<_> = out.lines.iter().map(ToString::to_string).collect();
        assert_eq!(lines.join("\n"), want);
    }
}

#[test]
fn aligned_list_matrix_has_a_hanging_indent() {
    let matrix = r"$$\begin{pmatrix}a&b\\c&d\end{pmatrix}$$";
    let src = format!("> 12. {matrix}");
    assert_eq!(render(&src, true), "│ 12. ⎛a  b⎞\n│     ⎝c  d⎠");
    let (ansi, _) = crate::render_markdown(&format!("12. {matrix}"), test_style::STYLE, true, None);
    assert_eq!(ansi.lines().count(), 2, "{ansi:?}");
}

#[test]
fn aligned_indented_quote_rails_survive_block_replacements() {
    let src = " > 公式 $$x^2$$\n >\n > | A |\n > |---|\n > | [B](/guide) |";
    assert_eq!(render(src, false), src);
    let (out, _) = render_markdown_ratatui_with_buffers_width(
        src,
        test_style::STYLE,
        true,
        &mut MarkdownBuffers::new(),
        None,
        Some(40),
    );
    let lines: Vec<_> = out.lines.iter().map(ToString::to_string).collect();
    assert!(lines.iter().all(|line| line.starts_with(" │")), "{lines:?}");
    assert_eq!(lines[1], " │   x²");
    assert_eq!(out.hyperlinks[0].column_range, 5..6);
    assert_eq!(render("  > > 文字 $$x^2$$", true), "  │ │ 文字\n  │ │   x²");
}

#[test]
fn list_marker_ends_before_item_content() {
    for (source, expected) in [
        ("-\n- next", "•\n• next"),
        ("-\tfirst\n-\tsecond", "•\tfirst\n•\tsecond"),
        ("> +\tformula", "│ •\tformula"),
        ("1) $$x^2$$\n\n   A. B", "1) x²\n\n   A. B"),
        ("12)\t$$x^2$$", "12)\tx²"),
        ("*\t$$x^2$$", "•\tx²"),
        (r"1\) literal", "1) literal"),
        (r"\- literal", "- literal"),
        ("1234567890. text", "1234567890. text"),
    ] {
        assert_eq!(render(source, true), expected, "{source:?}");
        assert_eq!(render(source, false), source);
        let mut stream = crate::StreamingMarkdownRenderer::new(test_style::STYLE, true);
        for ch in source.chars() {
            stream.push_and_render(ch.encode_utf8(&mut [0; 4]), None);
        }
        let output = stream.finish_into_output(None);
        assert_eq!(
            output
                .lines
                .iter()
                .map(ToString::to_string)
                .collect::<Vec<_>>()
                .join("\n"),
            expected,
            "{source:?}"
        );
    }
}

#[test]
fn unmatched_parentheses_stay_markdown_escapes() {
    for input in [
        r"1\) item",
        r"cost $5 \) end",
        r"left \(",
        r"\( without a close",
        r"**right \)**",
    ] {
        assert_eq!(crate::normalize_latex_delimiters(input), input);
        for (cut, _) in input.char_indices() {
            let (start, end) = input.split_at(cut);
            let mut stream = crate::LatexDelimiterNormalizer::new();
            assert_eq!(
                stream.push(start) + &stream.push(end) + &stream.finish(),
                input
            );
        }
    }
    assert_eq!(render(r"right \) and $x^2$", true), "right ) and x²");
    assert_eq!(render(r"\(x^2\) then \)", true), "x² then )");
}

#[test]
fn inline_math_never_consumes_a_new_paragraph_or_sibling_item() {
    for source in [
        "\\(first\n\nsecond\\)",
        "\\(first\r\n  \r\nsecond\\)",
        "> \\(first\n>\n> second\\)",
        "- \\(first\n- second\\)",
        "> - \\(first\n> - second\\)",
        "> > 1. \\(first\n> > 2. second\\)",
        "10) \\(first\n11) second\\)",
        "* \\(first\n+ second\\)",
    ] {
        assert_eq!(crate::normalize_latex_delimiters(source), source);
        for (cut, _) in source.char_indices() {
            let (left, right) = source.split_at(cut);
            let mut normalizer = crate::LatexDelimiterNormalizer::new();
            assert_eq!(
                normalizer.push(left) + &normalizer.push(right) + &normalizer.finish(),
                source
            );
        }
    }
    assert_eq!(
        render("- \\(first\n- second\\)", true),
        "• (first\n• second)"
    );
    assert_eq!(crate::normalize_latex_delimiters("\\(x\n+ y\\)"), "$x + y$");
    assert_eq!(
        crate::normalize_latex_delimiters("- \\(x\n  - y\\)"),
        "- $x - y$"
    );
}

#[test]
fn streaming_list_prefix_does_not_delay_digits_or_punctuation() {
    let mut normalizer = crate::LatexDelimiterNormalizer::new();
    let source = "12) \\(first\n13) second\\)";
    let mut out = String::new();
    for ch in source.chars() {
        out.push_str(&normalizer.push(ch.encode_utf8(&mut [0; 4])));
    }
    out.push_str(&normalizer.finish());
    assert_eq!(out, source);
    let mut normalizer = crate::LatexDelimiterNormalizer::new();
    assert_eq!(normalizer.push("42"), "42");
    assert_eq!(normalizer.push(")"), ")");
    assert_eq!(
        normalizer.push(" \\(first\n43) second\\)"),
        " \\(first\n43) second\\)"
    );
}

#[test]
fn list_continuations_align_with_body_without_changing_source() {
    for (source, expected) in [
        ("> 1. one  \n> next", "│ 1. one  \n│    next"),
        (
            "- first\n  - child\n\n  next\n more",
            "• first\n  • child\n\n  next\n  more",
        ),
        (
            ">    1.    第一段\n>        下一行",
            "│    1.    第一段\n│          下一行",
        ),
        ("- first\n next\n third", "• first\n  next\n  third"),
        ("> > 1. first\n> > next", "│ │ 1. first\n│ │    next"),
        ("- [x] first\n  second", "• [x] first\n      second"),
        (
            "- parent\n  - child\n   next",
            "• parent\n  • child\n    next",
        ),
        ("> - first\n>     next", "│ • first\n│     next"),
        ("- one\n\n> plain\n> next", "• one\n\n│ plain\n│ next"),
    ] {
        assert_eq!(render(source, true), expected, "{source:?}");
        assert_eq!(render(source, false), source);
        let mut stream = crate::StreamingMarkdownRenderer::new(test_style::STYLE, true);
        for ch in source.chars() {
            stream.push_and_render(ch.encode_utf8(&mut [0; 4]), None);
        }
        let output = stream.finish_into_output(None);
        assert_eq!(
            output
                .lines
                .iter()
                .map(ToString::to_string)
                .collect::<Vec<_>>()
                .join("\n"),
            expected
        );
    }
}

#[test]
fn inline_break_keeps_the_container_without_repeating_markers() {
    for (prefix, continuation) in [
        ("- ", "  "),
        ("11. ", "    "),
        ("- [ ] ", "      "),
        ("> - [x] ", "│       "),
        ("12. > ", "    │ "),
        ("> - > ", "│   │ "),
        ("  > ", "  │ "),
        ("> > - ", "│ │   "),
    ] {
        let text = format!("{prefix}first<br>second<BR />third");
        let output = render(&text, true);
        let mut lines = output.lines().skip(1);
        assert_eq!(
            lines.next(),
            Some(format!("{continuation}second").as_str()),
            "{text}"
        );
        assert_eq!(
            lines.next(),
            Some(format!("{continuation}third").as_str()),
            "{text}"
        );
        assert_eq!(render(&text, false), text);
    }
    assert_eq!(render("> `<br>`", true), "│ <br>");
}

#[test]
fn inline_break_retains_quote_style_and_link_columns() {
    let (out, _) = render_markdown_ratatui_with_buffers_width(
        "> - first<br/>[第二](https://example.org)",
        test_style::STYLE,
        true,
        &mut MarkdownBuffers::new(),
        None,
        Some(40),
    );
    let rail = &out.lines[1].spans[0];
    assert_eq!(rail.content, "│");
    assert_eq!(rail.style, out.lines[0].spans[0].style);
    let target = out.hyperlinks.first().unwrap();
    assert_eq!(target.line_index, 1);
    assert_eq!(target.column_range, 4..8);
    assert_eq!(target.url, "https://example.org");
    assert_eq!(out.line_source_map, [0, 0]);
}

#[test]
fn highlighted_inline_html_does_not_terminate_the_paragraph() {
    let syntect = crate::syntax::test_syntect();
    let mut stream = crate::StreamingMarkdownRenderer::new(test_style::STYLE, true);
    for chunk in ["press <kbd>", "Ctrl</kbd>", " to continue."] {
        stream.push_and_render(chunk, Some(syntect));
    }
    let view = stream.view();
    let lines: Vec<_> = view.lines.iter().map(ToString::to_string).collect();
    assert_eq!(lines, ["press <kbd>Ctrl</kbd> to continue."]);
}

#[test]
fn nested_list_fences_align_the_body_and_emit_each_quote_rail_once() {
    let syntect = crate::syntax::test_syntect();
    for (open, rest, first, next) in [
        ("- ", "  ", "• ", "  "),
        ("10. ", "    ", "10. ", "    "),
        ("> - ", ">   ", "│ • ", "│   "),
        ("- > ", "  > ", "• │ ", "  │ "),
        ("> - > ", ">   > ", "│ • │ ", "│   │ "),
        ("10. > - ", "    >   ", "10. │ • ", "    │   "),
    ] {
        let source = format!("{open}~~~rust\n{rest}start\n{rest}  next\n{rest}~~~");
        for syntax in [Some(syntect), None] {
            let mut stream = crate::StreamingMarkdownRenderer::new(test_style::STYLE, true);
            for line in source.split_inclusive('\n') {
                stream.push_and_render(line, syntax);
            }
            let view = stream.finish(syntax);
            let lines: Vec<_> = view.lines.iter().map(ToString::to_string).collect();
            assert_eq!(
                lines,
                [format!("{first}start"), format!("{next}  next")],
                "{source}"
            );
            assert_eq!(view.code_blocks[0].body, "start\n  next\n");
        }
        assert_eq!(render(&source, false), source);
    }
}

#[test]
fn display_math_after_a_quoted_list_marker_keeps_the_rails_in_place() {
    let matrix = r"$$\begin{pmatrix}a&b\\c&d\end{pmatrix}$$";
    for (opening, first, rest) in [
        ("- > ", "• │ ", "  │ "),
        ("10. > ", "10. │ ", "    │ "),
        ("> - > ", "│ • │ ", "│   │ "),
        ("- > > ", "• │ │ ", "  │ │ "),
    ] {
        let source = format!("{opening}{matrix}");
        assert_eq!(render(&source, false), source);
        assert_eq!(
            render(&source, true),
            format!("{first}⎛a  b⎞\n{rest}⎝c  d⎠")
        );
    }
    assert_eq!(render("- > $$\n  > x^2\n  > $$", true), "• │ x²");
}

#[test]
fn narrow_nested_tasks_keep_the_label_with_the_marker() {
    let source = "10. 10. 10. - [x] Start\n            - [ ] Next";
    for (width, pretty, expected) in [
        (18, true, "10. 10. 10.\n  • [x] Start\n  • [ ] Next"),
        (24, true, "10. 10. 10. • [x] Start\n            • [ ] Next"),
        (18, false, source),
    ] {
        let (out, _) = render_markdown_ratatui_with_buffers_width(
            source,
            test_style::STYLE,
            pretty,
            &mut MarkdownBuffers::new(),
            None,
            Some(width),
        );
        assert_eq!(
            out.lines
                .iter()
                .map(ToString::to_string)
                .collect::<Vec<_>>()
                .join("\n"),
            expected
        );
    }
}

#[test]
fn compact_tasks_preserve_indented_quote_rails() {
    let (out, _) = render_markdown_ratatui_with_buffers_width(
        "10. > 10. - [x] 开始\n    >     - [ ] 继续",
        test_style::STYLE,
        true,
        &mut MarkdownBuffers::new(),
        None,
        Some(18),
    );
    assert_eq!(
        out.lines
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
            .join("\n"),
        "10. │ 10.\n    │ • [x] 开始\n    │ • [ ] 继续"
    );
}

#[test]
fn narrow_quoted_tasks_move_inner_rails_with_the_task() {
    for (source, expected) in [
        (
            "10. 10. > - [x] Start\n        > - [ ] Next",
            "10. 10.\n  │ • [x] Start\n  │ • [ ] Next",
        ),
        (
            "> 10. > - [x] Start\n>     > - [ ] Next",
            "│ 10.\n│ │ • [x] Start\n│ │ • [ ] Next",
        ),
        (
            "10. > > - [x] Start\n    > > - [ ] Next",
            "10.\n  │ │ • [x] Start\n  │ │ • [ ] Next",
        ),
    ] {
        let (out, _) = render_markdown_ratatui_with_buffers_width(
            source,
            test_style::STYLE,
            true,
            &mut MarkdownBuffers::new(),
            None,
            Some(18),
        );
        assert_eq!(
            out.lines
                .iter()
                .map(ToString::to_string)
                .collect::<Vec<_>>()
                .join("\n"),
            expected
        );
    }
}

#[test]
fn compact_task_continuation_has_independent_quote_spans() {
    let (out, _) = render_markdown_ratatui_with_buffers_width(
        "> 10. > - [x] Start",
        test_style::STYLE,
        true,
        &mut MarkdownBuffers::new(),
        None,
        Some(18),
    );
    let task = out.lines.get(1).expect("compact task row");
    let bars = task.spans.iter().filter(|span| span.content == "│").count();
    assert_eq!(bars, 2, "{task:?}");
}

#[test]
fn nested_task_does_not_repeat_an_outer_bullet_after_a_quote() {
    let (out, _) = render_markdown_ratatui_with_buffers_width(
        "> > - - [x] Start\n> >   - [ ] Next",
        test_style::STYLE,
        true,
        &mut MarkdownBuffers::new(),
        None,
        Some(14),
    );
    assert_eq!(
        out.lines
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
            .join("\n"),
        "│ │ •\n│ │ • [x] Start\n│ │ • [ ] Next"
    );
}

#[test]
fn unhighlighted_code_keeps_only_relative_indentation() {
    for source in [
        "    left()\n    next()\n      inside()\n\n    end()",
        "   ```\n   left()\n   next()\n     inside()\n\n   end()\n   ```",
        "1. Intro\n\n       left()\n       next()\n         inside()\n\n       end()",
        "1. Intro\n\n   ~~~\n   left()\n   next()\n     inside()\n\n   end()\n   ~~~",
        "\tleft()\n\tnext()\n\t  inside()\n\n\tend()",
    ] {
        let check = |output: &str| {
            let lines: Vec<_> = output.lines().filter(|line| line.contains("()")).collect();
            assert_eq!(
                lines,
                ["left()", "next()", "  inside()", "end()"],
                "{source}"
            );
            assert!(output.contains("inside()\n\nend()"), "{output:?}");
        };
        check(&render(source, true));
        assert_eq!(render(source, false), source);
        let mut stream = crate::StreamingMarkdownRenderer::new(test_style::STYLE, true);
        for line in source.split_inclusive('\n') {
            stream.push_and_render(line, None);
        }
        let view = stream.finish(None);
        check(
            &view
                .lines
                .iter()
                .map(ToString::to_string)
                .collect::<Vec<_>>()
                .join("\n"),
        );
    }
}

#[test]
fn hard_break_markers_are_hidden_only_in_pretty_text() {
    for source in ["first\\\nsecond", "first\\\r\nsecond"] {
        assert_eq!(render(source, true), "first\nsecond");
        assert_eq!(render(source, false), "first\\\nsecond");
    }
    assert_eq!(render("first  \nsecond", true), "first  \nsecond");
    assert_eq!(render("> left\\\n> right", true), "│ left\n│ right");
    assert_eq!(render("    left\\\n    right", true), "left\\\nright");
}

#[test]
fn quoted_indented_code_uses_the_same_inset_as_a_fence() {
    for prefix in ["> ", "> > ", "  > "] {
        let source = format!(
            "{prefix}Intro\n{prefix}\n{prefix}    left\n{prefix}      inside\n{prefix}    right"
        );
        let fence = format!(
            "{prefix}Intro\n{prefix}\n{prefix}~~~\n{prefix}left\n{prefix}  inside\n{prefix}right\n{prefix}~~~"
        );
        assert_eq!(render(&source, true), render(&fence, true), "{source}");
        assert_eq!(render(&source, false), source);
    }
}
