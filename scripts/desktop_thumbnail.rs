//! Downsample RGBA screen captures when both axes shrink at least twofold.
pub(super) fn thumbnail(frame: &image::RgbaImage, width: u32, height: u32) -> image::RgbaImage {
    // Match image::imageops::thumbnail's block boundaries for >= 2x reductions.
    // Walk contiguous RGBA bytes instead of converting each pixel generically.
    fn span(i: u32, scale: f32, limit: u32) -> std::ops::Range<usize> {
        let start = i as f32 * scale;
        let first = (start.ceil() as u32).min(limit - 1);
        let end = ((start + scale).ceil() as u32).min(limit);
        first as usize..end as usize
    }
    let sx = frame.width() as f32 / width as f32;
    let sy = frame.height() as f32 / height as f32;
    let stride = frame.width() as usize * 4;
    let columns: Vec<_> = (0..width).map(|x| span(x, sx, frame.width())).collect();
    let mut out = image::RgbaImage::new(width, height);
    for (y, row) in out.rows_mut().enumerate() {
        let rows = span(y as u32, sy, frame.height());
        for (pixel, xs) in row.zip(&columns) {
            let n = (rows.len() * xs.len()) as u64;
            let mut sums = [n / 2; 4];
            for r in rows.clone() {
                let offset = r * stride;
                let bytes = &frame.as_raw()[offset + xs.start * 4..offset + xs.end * 4];
                for rgba in bytes.as_chunks::<4>().0 {
                    for c in 0..4 {
                        sums[c] += u64::from(rgba[c]);
                    }
                }
            }
            *pixel = image::Rgba(sums.map(|sum| (sum / n) as u8));
        }
    }
    out
}
