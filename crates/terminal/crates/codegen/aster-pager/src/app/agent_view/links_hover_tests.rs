use super::{AgentView, has_native_link_hover, test_fixtures::make_agent};
use crate::render::osc8::{LinkOverlay, LinkTarget};
use crate::scrollback::VisibleLink;
use ratatui::layout::Rect;

fn install_link(agent: &mut AgentView) -> Rect {
    let rect = Rect::new(4, 5, 6, 1);
    agent.visible_link_map.rebuild(
        1,
        &LinkOverlay::new(),
        vec![VisibleLink {
            rects: vec![rect],
            target: LinkTarget::Url("https://example.com".into()),
            id: None,
        }],
    );
    rect
}

#[test]
fn hover_reads_modifier_only_over_an_actionable_link() {
    let mut agent = make_agent();
    let unexpected = || panic!("modifier queried without an actionable link");
    assert!(!agent.update_hovered_link(unexpected));

    let rect = install_link(&mut agent);
    assert!(!agent.update_hovered_link(unexpected));
    agent.last_mouse_pos = (4, 5);
    agent.frame_occluder_rects.push(rect);
    agent.hovered_link_idx = Some(0);
    assert!(agent.update_hovered_link(unexpected));
    assert_eq!(agent.hovered_link_idx, None);
    agent.frame_occluder_rects.clear();
    if has_native_link_hover() {
        assert!(!agent.update_hovered_link(unexpected));
    } else {
        assert!(agent.update_hovered_link(|| true));
        assert_eq!(agent.hovered_link_idx, Some(0));
        assert!(agent.update_hovered_link(|| false));
        assert_eq!(agent.hovered_link_idx, None);
    }
}

#[test]
fn click_reads_modifier_only_after_a_visible_link_hit() {
    let mut agent = make_agent();
    let unexpected = || panic!("modifier queried for a non-link click");
    assert!(!agent.try_arm_link_click(4, 5, unexpected));
    let rect = install_link(&mut agent);
    assert!(!agent.try_arm_link_click(3, 5, unexpected));
    agent.frame_occluder_rects.push(rect);
    assert!(!agent.try_arm_link_click(4, 5, unexpected));
    agent.frame_occluder_rects.clear();
    if has_native_link_hover() {
        assert!(!agent.try_arm_link_click(4, 5, unexpected));
    } else {
        assert!(!agent.try_arm_link_click(4, 5, || false));
        assert!(agent.pending_link_click.is_none());
        assert!(agent.try_arm_link_click(4, 5, || true));
        assert!(agent.pending_link_click.is_some());
    }
}
