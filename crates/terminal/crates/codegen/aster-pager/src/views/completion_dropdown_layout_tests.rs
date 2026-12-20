use super::*;

#[test]
fn long_completions_remain_distinguishable_with_or_without_descriptions() {
    for description in ["", "Project file"] {
        let state = CompletionDropdownState {
            open: true,
            items: (0..3)
                .map(|i| {
                    let name = format!("app/documentation/使用说明/long_example_{i}.md");
                    CompletionItemParsed {
                        display: name.clone(),
                        insert_text: name,
                        description: description.into(),
                        ..Default::default()
                    }
                })
                .collect(),
            ..Default::default()
        };
        for (width, height) in [(18, 1), (20, 3), (40, 3), (80, 3)] {
            let area = Rect::new(0, 0, width, height);
            let mut buf = Buffer::empty(area);
            render_dropdown(&mut buf, area, &state, &Theme::default());
            for y in 0..height {
                let line: String = (0..width).map(|x| buf[(x, y)].symbol()).collect();
                assert!(line.contains(&format!("{y}.md")), "{width} {line}");
                if width == 80 && description.is_empty() {
                    assert!(!line.contains('…'), "{line}");
                }
            }
        }
    }
}
