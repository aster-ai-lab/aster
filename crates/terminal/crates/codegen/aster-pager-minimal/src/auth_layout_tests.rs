use super::*;

#[test]
fn compact_trust_preserves_wide_workspace_and_actions() {
    let theme = Theme::current();
    let path = "/项目目录/多人协作/仓库名称/我的测试项目";
    let hint = MinimalAuthHint::TrustFolder {
        workspace: PathBuf::from(path),
    };
    for (width, height) in [(20, 7), (24, 9), (40, 13)] {
        let area = Rect::new(0, 0, width, height);
        let mut b = Buffer::empty(area);
        render_auth(&mut b, area, &theme, &hint);
        let text = crate::buffer_text(&b);
        let joined = text.split_whitespace().collect::<String>();
        assert!(joined.contains(path), "{text}");
        assert!(text.contains("trust") && text.contains("quit"), "{text}");
        assert!(text.contains("run") && text.contains("edit"), "{text}");
        for y in 0..height {
            for x in 0..width {
                if unicode_width::UnicodeWidthStr::width(b[(x, y)].symbol()) == 2 {
                    assert!(x + 1 < width && b[(x + 1, y)].symbol() == " ", "{text}");
                }
            }
        }
    }
}

#[test]
fn short_login_keeps_device_code_and_wait_status() {
    let hint = MinimalAuthHint::SigningIn {
        url: Some("https://example.invalid/device?user_code=ABCD-EFGH".into()),
        code: Some("ABCD-EFGH".into()),
    };
    let area = Rect::new(0, 0, 20, 7);
    let mut b = Buffer::empty(area);
    render_auth(&mut b, area, &Theme::current(), &hint);
    let text = crate::buffer_text(&b);
    assert!(
        text.contains("Code: ABCD-EFGH") && text.contains("Waiting"),
        "{text}"
    );
    assert!(
        text.split_whitespace()
            .collect::<String>()
            .contains("https://example.invalid/device?user_code=ABCD-EFGH")
    );
}
