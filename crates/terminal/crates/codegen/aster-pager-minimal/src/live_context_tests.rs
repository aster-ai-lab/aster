use super::*;

#[test]
fn prompt_info_distinguishes_missing_usage_and_zero() {
    let mut agent = super::tests::agent();
    let theme = Theme::current();
    let area = Rect::new(0, 0, 120, 1);
    for available in [false, true] {
        agent.context_state = Some(aster_shell::session::ContextInfo {
            total: 1_000_000,
            usage_available: Some(available),
            ..Default::default()
        });
        let mut buffer = Buffer::empty(area);
        render_prompt_info(&mut buffer, area, &agent, 0, "/transcript", &theme);
        let text: String = (0..area.width)
            .filter_map(|x| buffer.cell((x, 0)).map(|cell| cell.symbol()))
            .collect();
        if available {
            assert!(text.contains("0 / 1.0M (0%)"), "{text}");
        } else {
            assert!(text.contains("— / 1.0M"), "{text}");
            assert!(!text.contains('%'), "{text}");
        }
    }
}

#[test]
fn prompt_info_keeps_context_and_transcript_visible_beside_a_long_model() {
    let mut agent = super::tests::agent();
    let model = "mock/team-reasoning-多語驗證-review-release-coverage-large-instruct";
    agent.session.models.current = Some(model.into());
    agent.context_state = Some(aster_shell::session::ContextInfo {
        used: 84_000,
        total: 100_000,
        ..Default::default()
    });
    let theme = Theme::current();
    for width in [68, 96, 140] {
        let area = Rect::new(0, 0, width, 1);
        let mut buffer = Buffer::empty(area);
        render_prompt_info(&mut buffer, area, &agent, 0, "ctrl+o transcript", &theme);
        let text: String = (0..area.width)
            .filter_map(|x| buffer.cell((x, 0)).map(|cell| cell.symbol()))
            .collect();
        assert!(text.starts_with("mock/team-reasoning"), "{width} {text}");
        assert!(text.contains("84K / 100K (84%) /compact"), "{width} {text}");
        assert!(
            text.trim_end().ends_with("ctrl+o transcript"),
            "{width} {text}"
        );
        if width == 140 {
            let painted_model = text.split(" · ").next().unwrap().replace(' ', "");
            assert_eq!(painted_model, model);
        } else {
            assert!(text.contains('…'), "{width} {text}");
        }
    }
}
