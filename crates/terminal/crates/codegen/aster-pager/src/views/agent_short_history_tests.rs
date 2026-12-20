use super::{AgentViewLayout, AgentViewLayoutParams, Rect};

#[test]
fn short_history_preserves_the_header_and_prompt_during_resize() {
    for width in [24, 80] {
        for height in 6..=16 {
            for prompt_height in 1..=height / 2 {
                for shortcuts_height in 0..=1 {
                    let area = Rect::new(2, 3, width, height);
                    let layout = AgentViewLayout::compute(AgentViewLayoutParams {
                        area,
                        compact: true,
                        prompt_height,
                        shortcuts_height,
                        ..Default::default()
                    });
                    assert_eq!(
                        layout.status_bar.height, 1,
                        "{area:?}, prompt {prompt_height}"
                    );
                    assert_eq!(layout.status_bar.bottom(), layout.scrollback.y);
                    assert_eq!(layout.scrollback.bottom(), layout.prompt.y);
                    assert_eq!(layout.prompt.height, prompt_height);
                    assert_eq!(layout.shortcuts.height, shortcuts_height);
                    assert_eq!(layout.shortcuts.bottom(), area.bottom());
                    assert_eq!(
                        layout.scrollback.height,
                        height - 1 - shortcuts_height - prompt_height
                    );
                }
            }
        }
    }
}
