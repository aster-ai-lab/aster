use super::*;

#[test]
fn short_critical_message_survives_narrow_dismissible_banner() {
    let alerts = [aster_announcements::RemoteAnnouncement {
        severity: Some("critical".into()),
        message: Some("Outage".into()),
        ..Default::default()
    }];
    for width in [20, 24, 30, 34, 35, 40] {
        let area = Rect::new(0, 0, width, 2);
        let mut buf = Buffer::empty(area);
        let hits = render_banner(
            area,
            &mut buf,
            &alerts,
            &BTreeSet::new(),
            false,
            false,
            true,
        );
        let message: String = (0..width).map(|x| buf[(x, 1)].symbol()).collect();
        assert_eq!(hits.hide, Some(Rect::new(width - 6, 0, 6, 1)));
        let expected = if width >= 35 {
            "  Outage  hide: /announcements hide"
        } else {
            "  Outage"
        };
        assert_eq!(message.trim_end(), expected);
    }
}
