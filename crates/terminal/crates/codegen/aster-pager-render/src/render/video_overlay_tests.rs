use super::*;

#[test]
fn title_and_playback_stay_within_the_frame_at_minimum_width() {
    for width in [20, 24, 60] {
        let mut viewer = VideoViewerState::test_stub();
        viewer.title = Some("终端回放 · 滚动与窗口尺寸调整演示.mp4".into());
        viewer.video_width = 1920;
        viewer.video_height = 1080;
        viewer.duration_secs = 10.0;
        let area = Rect::new(2, 1, width, 8);
        let mut buf = Buffer::empty(Rect::new(0, 0, width + 4, 10));
        let rect = render_video_overlay(
            &mut buf,
            area,
            &viewer,
            Color::Black,
            Color::White,
            Color::Gray,
        )
        .unwrap();
        assert_eq!(buf[(rect.x, rect.y)].symbol(), "╭");
        assert_eq!(buf[(rect.right() - 1, rect.y)].symbol(), "╮");
        assert_eq!(buf[(rect.right(), rect.y)].symbol(), " ");
        let row = |y| {
            (rect.x..rect.right())
                .map(|x| buf[(x, y)].symbol())
                .collect::<String>()
        };
        let title = row(rect.y);
        if width < 60 {
            assert!(title.contains('…'), "{title}");
        }
        let progress = row(rect.bottom() - 1);
        assert!(progress.contains("0:00/0:10"), "{progress}");
    }
}

#[test]
fn title_padding_is_balanced_in_terminal_columns() {
    let mut viewer = VideoViewerState::test_stub();
    viewer.title = Some("中文".into());
    let area = Rect::new(0, 0, 40, 10);
    let mut buf = Buffer::empty(area);
    let rect = render_video_overlay(
        &mut buf,
        area,
        &viewer,
        Color::Black,
        Color::White,
        Color::Gray,
    )
    .unwrap();
    let left = (rect.x + 1..rect.right() - 1)
        .take_while(|&x| buf[(x, rect.y)].symbol() == "─")
        .count();
    let right = (rect.x + 1..rect.right() - 1)
        .rev()
        .take_while(|&x| buf[(x, rect.y)].symbol() == "─")
        .count();
    assert!(left.abs_diff(right) <= 1, "{left} and {right}");
}
