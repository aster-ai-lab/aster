use super::*;

#[test]
fn plain_rows_preserve_distinct_model_suffixes_and_click_indices() {
    let theme = Theme::default();
    for prefix in ["alpha/flash", "远程/模型", "👩‍💻/e\u{301}quipe"] {
        let snapshot = SlashSnapshot {
            open: true,
            matches: (0..12)
                .map(|i| {
                    let name = format!("{prefix}-{i:02}");
                    SuggestionRow {
                        display: if i == 0 {
                            format!("{name} (current)")
                        } else {
                            name.clone()
                        },
                        insert_text: name,
                        description: String::new(),
                        tag: None,
                        provenance: None,
                        indices: Vec::new(),
                    }
                })
                .collect(),
            ..Default::default()
        };
        for width in [13, 21, 48] {
            let area = Rect::new(1, 1, width, 5);
            let mut buf = Buffer::empty(area);
            let hit = render_dropdown(&mut buf, area, &snapshot, None, &theme);
            assert!(hit.has_scrollbar);
            for row in 0..area.height {
                let y = area.y + row;
                let text = (area.x..area.right() - 2)
                    .map(|x| buf[(x, y)].symbol())
                    .collect::<String>();
                assert!(text.contains(&format!("-{row:02}")), "{width}: {text}");
                assert_eq!(
                    hit.item_at(area, (area.x, y).into()),
                    Some(usize::from(row))
                );
            }
        }
    }
}

#[test]
fn narrow_commands_keep_distinct_click_rows_instead_of_vertical_help() {
    let snapshot = SlashSnapshot {
        open: true,
        matches: ["/tutorial", "/settings", "/config"]
            .into_iter()
            .map(|name| SuggestionRow {
                display: name.into(),
                insert_text: name.into(),
                description: "Quick tips to get the most out of Aster".into(),
                tag: None,
                provenance: None,
                indices: Vec::new(),
            })
            .collect(),
        ..Default::default()
    };
    for width in 10..=29 {
        assert_eq!(desired_item_rows(&snapshot.matches, width), 3);
        let area = Rect::new(0, 0, width, 3);
        let mut buf = Buffer::empty(area);
        let hit = render_dropdown(&mut buf, area, &snapshot, None, &Theme::default());
        assert_eq!(hit.row_items, [0, 1, 2]);
        assert!(!hit.has_scrollbar);
        for row in 0..3 {
            assert_eq!(
                hit.item_at(area, (width - 1, row).into()),
                Some(usize::from(row))
            );
            assert_eq!(buf[(2, row)].symbol(), "/");
        }
    }
}

#[test]
fn first_clickable_line_always_names_its_command() {
    let mut snapshot = SlashSnapshot {
        open: true,
        matches: (0..6)
            .map(|i| SuggestionRow {
                display: format!("/cmd{i}"),
                insert_text: format!("/cmd{i}"),
                description: "Open the dashboard and review the selected task".into(),
                indices: vec![],
                tag: None,
                provenance: None,
            })
            .collect(),
        ..Default::default()
    };
    for selected in 0..snapshot.matches.len() {
        snapshot.selected = selected;
        for height in 1..=8 {
            let area = Rect::new(1, 1, 40, height);
            let mut buf = Buffer::empty(area);
            let hit = render_dropdown(&mut buf, area, &snapshot, None, &Theme::default());
            let first = hit.item_at(area, (area.x, area.y).into()).unwrap();
            let line: String = (area.x..area.right())
                .map(|x| buf[(x, area.y)].symbol())
                .collect();
            assert!(
                line.contains(&format!("/cmd{first}")),
                "{selected} {height} {line}"
            );
            assert!(hit.row_items.contains(&selected));
        }
    }
}
