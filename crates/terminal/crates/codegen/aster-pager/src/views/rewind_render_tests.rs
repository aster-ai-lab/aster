use super::*;

#[test]
fn confirmation_keeps_its_question_and_a_whole_grapheme_preview() {
    let phase = RewindPhase::Confirm {
        target_prompt_index: 3,
        active_idx: 0,
        prompt_preview: Some("👩‍💻重新验证上下文和工作区".into()),
    };
    for (width, prefix, suffix) in [
        (14, "Rewind?", "Rewind?"),
        (25, "Rewind to “👩‍💻", "…”?"),
        (40, "Rewind conversation to “👩‍💻", "…”?"),
        (80, "Rewind conversation to “👩‍💻", "”?"),
    ] {
        let area = Rect::new(0, 0, width, 8);
        let mut buffer = Buffer::empty(area);
        render_rewind_overlay(&mut buffer, area, &phase, true);
        let row: String = (3..width - 2).map(|x| buffer[(x, 1)].symbol()).collect();
        assert!(row.starts_with(prefix), "{width}: {row:?}");
        assert!(row.trim_end().ends_with(suffix), "{width}: {row:?}");
        if width == 80 {
            assert!(row.contains('区') && !row.contains('…'), "{row:?}");
        }
    }
}

#[test]
fn error_marks_clipping_and_preserves_a_combining_accent() {
    let area = Rect::new(0, 0, 13, 8);
    let phase = RewindPhase::Error {
        message: "e\u{301}中文中文中文".into(),
    };
    let mut buffer = Buffer::empty(area);
    render_rewind_overlay(&mut buffer, area, &phase, true);
    let row: String = (3..area.width - 2)
        .map(|x| buffer[(x, 2)].symbol())
        .collect();
    assert!(row.starts_with("e\u{301}"), "{row:?}");
    assert!(row.trim_end().ends_with('…'), "{row:?}");
}
