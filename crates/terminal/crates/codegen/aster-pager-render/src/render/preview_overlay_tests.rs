use super::*;

#[test]
fn short_preview_keeps_both_ends_and_counts_all_hidden_rows() {
    for (height, count, hidden) in [(5, 12, 10), (6, 6, 3), (7, 8, 4)] {
        let area = Rect::new(2, 2, 24, height);
        let mut buf = Buffer::empty(area);
        let text = (1..=count)
            .map(|n| format!("row {n}"))
            .collect::<Vec<_>>()
            .join("\n");
        let rect = render_preview_overlay(
            &mut buf,
            area,
            &text,
            PreviewStyle::new(Color::Black, Color::White, Color::Gray),
            PreviewConfig::default(),
        )
        .unwrap();
        let rows: Vec<_> = (rect.y + 1..rect.bottom() - 1)
            .map(|y| {
                (rect.x + 1..rect.right() - 1)
                    .map(|x| buf[(x, y)].symbol())
                    .collect::<String>()
            })
            .collect();
        assert!(rows[0].contains("row 1"));
        assert!(
            rows.last().unwrap().contains(&format!("row {count}")),
            "{rows:?}"
        );
        assert!(
            rows.iter()
                .any(|s| s.contains('⋮') && s.contains(&hidden.to_string())),
            "{rows:?}"
        );
    }
}

#[test]
fn preview_gap_cannot_push_the_box_above_its_parent() {
    let area = Rect::new(2, 2, 24, 6);
    for gap in [1, 10] {
        let mut buf = Buffer::empty(Rect::new(0, 0, 28, 10));
        let cfg = PreviewConfig {
            bottom_gap: gap,
            ..Default::default()
        };
        let rect = render_preview_overlay(
            &mut buf,
            area,
            "first\n2\n3\nlast",
            PreviewStyle::new(Color::Black, Color::White, Color::Gray),
            cfg,
        );
        if gap == 1 {
            let rect = rect.unwrap();
            assert!(
                rect.y >= area.y && rect.bottom() == area.bottom() - 1,
                "{rect:?}"
            );
        } else {
            assert!(rect.is_none());
        }
    }
}
