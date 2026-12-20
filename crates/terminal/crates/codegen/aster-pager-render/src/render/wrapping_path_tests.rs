use super::{word_wrap_line_with_joiners, wrap_byte_ranges_matching, wrap_ranges_trim};
use ratatui::text::Line;

#[test]
fn trailing_parenthesis_stays_with_the_last_path_component() {
    for (source, width, expected) in [
        ("docs/1234567890)", 15, "1234567890)"),
        // Unicode line breaks already allow the two ideographs to split.
        ("目录/1234)", 9, "录/1234)"),
    ] {
        let ranges = wrap_ranges_trim(source, width);
        assert_eq!(ranges.len(), 2);
        assert_eq!(&source[ranges[1].clone()], expected);
        assert_eq!(ranges[0].end, ranges[1].start);
        let line = Line::raw(source);
        let (rows, joins) = word_wrap_line_with_joiners(&line, width);
        assert_eq!(rows[1].to_string(), expected);
        assert_eq!(joins[1].as_deref(), Some(""));
        assert_eq!(rows[0].to_string() + &rows[1].to_string(), source);
        assert!(rows.iter().all(|row| row.width() <= width));
        assert_eq!(wrap_byte_ranges_matching(source, width), ranges);
    }
    let unwrapped = wrap_ranges_trim("docs/1234567890)", 16);
    assert_eq!(unwrapped.len(), 1);
    assert_eq!(unwrapped[0], 0..16);
}

#[test]
fn hard_split_preserves_a_multibyte_path_component() {
    let source = "目录/1234)";
    let options = textwrap::Options::new(9).word_separator(textwrap::WordSeparator::AsciiSpace);
    let ranges = wrap_ranges_trim(source, options);
    assert_eq!(ranges.len(), 2);
    assert_eq!(&source[ranges[0].clone()], "目录/");
    assert_eq!(&source[ranges[1].clone()], "1234)");
    let line = Line::raw(source);
    let (rows, _) = word_wrap_line_with_joiners(
        &line,
        super::RtOptions::new(9).word_separator(textwrap::WordSeparator::AsciiSpace),
    );
    assert_eq!(rows[1].to_string(), "1234)");
}

#[test]
fn code_indentation_shares_the_first_row_with_a_long_token() {
    for source in [
        "    println!(\"你好\");",
        "    abcdefghijklmnop",
        "    漢字漢字漢字",
    ] {
        let line = Line::raw(source);
        for width in 6..=12 {
            let (rows, joins) =
                super::wrap_code_line_with_joiners(&line, super::RtOptions::new(width));
            let first = rows.first().unwrap().to_string();
            assert!(
                first.starts_with("    ") && !first.trim().is_empty(),
                "{width} {first:?}"
            );
            let mut copy = String::new();
            for (row, join) in rows.iter().zip(joins) {
                assert!(row.width() <= width);
                copy.push_str(join.as_deref().unwrap_or_default());
                copy.push_str(&row.to_string());
            }
            assert_eq!(copy, source);
        }
    }
}

#[test]
fn joined_emoji_use_the_same_columns_for_wrapping_and_highlights() {
    for emoji in ["👩‍💻", "👨‍👩‍👧‍👦", "🏳️‍🌈"] {
        let text = emoji.repeat(11);
        let line = Line::raw(&text);
        let (rows, _) = word_wrap_line_with_joiners(&line, 21usize);
        assert_eq!(rows[0].to_string(), emoji.repeat(10));
        assert_eq!(rows[1].to_string(), emoji);
        let ranges = wrap_byte_ranges_matching(&text, 21);
        assert_eq!(ranges, [0..10 * emoji.len(), 10 * emoji.len()..text.len()]);
        let hits = super::byte_range_to_row_cols(&text, &ranges, 9 * emoji.len()..text.len());
        assert_eq!((hits[0].col_start, hits[0].col_end), (18, 20));
        assert_eq!((hits[1].col_start, hits[1].col_end), (0, 2));
    }
}
