//! Pixel equivalence for the companion's large-reduction path.
mod desktop_thumbnail;

#[test]
fn preserves_block_averages_and_alpha() {
    for (w, h, x, y) in [
        (7, 5, 1, 1),
        (15, 19, 4, 3),
        (64, 48, 32, 24),
        (2560, 2880, 683, 768),
        (3840, 2160, 1024, 576),
    ] {
        let frame = image::RgbaImage::from_fn(w, h, |i, j| {
            image::Rgba([i as u8, j as u8, (i * j) as u8, (i ^ j) as u8])
        });
        let reference = image::imageops::thumbnail(&frame, x, y);
        let actual = desktop_thumbnail::thumbnail(&frame, x, y);
        assert!(actual == reference, "{w}x{h} to {x}x{y}");
    }
}
