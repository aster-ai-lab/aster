use super::{LogoTier, WelcomeLayout, WelcomeLayoutInput};
use ratatui::layout::Rect;

#[test]
fn stacked_logo_fits_its_columns_even_with_spare_height() {
    let compact = LogoTier::Compact.columns();
    let full = LogoTier::Full.columns();
    for (width, expected) in [
        (compact - 1, LogoTier::Hidden),
        (compact, LogoTier::Compact),
        (full - 1, LogoTier::Compact),
        (full, LogoTier::Full),
    ] {
        let layout = WelcomeLayout::compute_stacked(WelcomeLayoutInput {
            content_area: Rect::new(0, 0, width, 40),
            menu_height: 4,
            ..Default::default()
        });
        assert_eq!(layout.logo_tier, expected, "{width} columns");
        assert!(layout.logo_tier.columns() <= layout.logo.width);
        assert_eq!(layout.logo.height, expected.rows());
    }
}
