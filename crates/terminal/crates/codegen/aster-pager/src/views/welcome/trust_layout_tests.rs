use super::*;

#[test]
fn trust_question_and_warning_remain_complete_above_choices() {
    let _guard = crate::theme::cache::pin_theme();
    for (width, height) in [(32, 24), (48, 16), (80, 24)] {
        let area = Rect::new(0, 0, width, height);
        let mut buf = Buffer::empty(area);
        render_welcome_trust(
            area,
            &mut buf,
            &Theme::current(),
            std::path::Path::new("demo"),
            Some(1),
            2,
            false,
        );
        let rows = buf
            .content()
            .chunks(usize::from(width))
            .map(|row| row.iter().map(|cell| cell.symbol()).collect::<String>())
            .collect::<Vec<_>>();
        let text = rows
            .join(" ")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        assert!(text.contains("Do you trust the contents of this directory? demo Aster may run or modify contents in this directory, posing security risks."),"{width}: {text}");
        assert!(
            text.contains("Yes, proceed") && text.contains("No, quit"),
            "{width}: {text}"
        );
    }
}
