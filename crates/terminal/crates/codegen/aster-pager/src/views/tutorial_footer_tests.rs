use super::*;
use crate::views::modal_window::footer_tests::click;

fn press(st: &mut TutorialState, label: &str) -> TutorialOutcome {
    let area = Rect::new(0, 0, 36, 16);
    let mut buf = Buffer::empty(area);
    render_tutorial(&mut buf, area, st, false);
    if st.screen == TutorialScreen::List {
        let hits = st.picker.hit_areas.as_ref().unwrap();
        assert!(hits.entry_indices.contains(&st.picker.selected));
    }
    let mouse = click(&buf, &st.window, label);
    handle_tutorial_input(&Event::Mouse(mouse), st)
}

#[test]
fn narrow_tour_footer_reaches_every_topic_and_returns_from_guides() {
    let mut st = TutorialState::new();
    press(&mut st, "Enter open");
    for (index, topic) in TUTORIAL_TOPICS.iter().enumerate() {
        assert_eq!(st.screen, TutorialScreen::Topic { index });
        if topic.go_deeper.is_some() {
            press(&mut st, "d go deeper");
            assert_eq!(st.screen, TutorialScreen::Guide { topic: index });
            press(&mut st, "Esc back");
            assert_eq!(st.screen, TutorialScreen::Topic { index });
        }
        press(
            &mut st,
            if index + 1 == TUTORIAL_TOPICS.len() {
                "→ done"
            } else {
                "→ next"
            },
        );
    }
    assert_eq!(st.screen, TutorialScreen::List);
    assert_eq!(st.viewed.len(), TUTORIAL_TOPICS.len());
    press(&mut st, "Enter open");
    assert_eq!(
        st.screen,
        TutorialScreen::Topic {
            index: TUTORIAL_TOPICS.len() - 1
        }
    );
    press(&mut st, "Esc list");
    assert_eq!(st.screen, TutorialScreen::List);
    assert_eq!(press(&mut st, "Esc done"), TutorialOutcome::Closed);
}

#[test]
fn tour_arrows_navigate_topics_and_scroll_guides() {
    let mut st = TutorialState::new();
    press(&mut st, "↓");
    assert_eq!(st.picker.selected, 1);
    press(&mut st, "↑");
    assert_eq!(st.picker.selected, 0);
    let index = TUTORIAL_TOPICS
        .iter()
        .position(|topic| topic.go_deeper.is_some())
        .unwrap();
    st.open_topic(index);
    press(&mut st, "d go deeper");
    assert_eq!(st.scroll, 0);
    press(&mut st, "↓");
    assert!(st.scroll > 0);
    press(&mut st, "↑");
    assert_eq!(st.scroll, 0);
}
