#![cfg(all(target_os = "linux", feature = "pdfium"))]

use std::io::BufReader;
use std::path::PathBuf;

use aster_office::{
    NativeOfficeLayoutEnvironment, NativeOfficeLayoutRenderer, NativeOfficePdfPageInventoryOptions,
    NativeOfficePdfiumLayoutRenderer,
};
use sha2::{Digest, Sha256};

#[tokio::test]
async fn renders_cjk_with_the_bundled_font_directory() {
    let Some(library) = std::env::var_os("ASTER_OFFICE_TEST_PDFIUM_LIBRARY") else {
        return;
    };
    let library = PathBuf::from(library);
    let font_directory = library.parent().unwrap();
    let font = std::fs::read(font_directory.join("NotoSansHans-Regular.otf")).unwrap();
    let font_hash = format!("{:x}", Sha256::digest(&font));
    let output = tempfile::tempdir().unwrap();

    let invalid = NativeOfficePdfiumLayoutRenderer::from_library_with_font_directory(
        &library, &font_hash, &library,
    )
    .await
    .unwrap_err();
    assert_eq!(invalid.code, "use.office.pdfium_font_directory_invalid");
    let renderer = NativeOfficePdfiumLayoutRenderer::from_library_with_font_directory(
        &library,
        &font_hash,
        font_directory,
    )
    .await
    .unwrap();

    let source = output.path().join("中文验证.pdf");
    std::fs::write(
        &source,
        include_bytes!("fixtures/pdfium_unembedded_cjk.pdf"),
    )
    .unwrap();
    let max_source_bytes = 1_048_576;
    let timeout_ms = 10_000;
    let revision = renderer
        .source_revision(&source, max_source_bytes, timeout_ms)
        .await
        .unwrap();
    let inventory = renderer
        .inventory_pages(
            &source,
            revision,
            NativeOfficePdfPageInventoryOptions {
                max_pages: 1,
                max_source_bytes,
                dpi_milli: 144_000,
                timeout_ms,
            },
        )
        .await
        .unwrap();
    assert_eq!(inventory.pages.len(), 1);
    let inspection = renderer
        .inspect_inventoried_page(
            &source,
            &inventory,
            inventory.pages[0].unit.clone(),
            NativeOfficeLayoutEnvironment::new("zh-CN", "UTC"),
        )
        .unwrap();
    let raster = output.path().join("page.png");
    renderer
        .render(inspection.into_render_request(&raster, 4_194_304, timeout_ms))
        .await
        .unwrap();

    let source = BufReader::new(std::fs::File::open(raster).unwrap());
    let mut decoder = png::Decoder::new(source).read_info().unwrap();
    let mut pixels = vec![0; decoder.output_buffer_size()];
    let frame = decoder.next_frame(&mut pixels).unwrap();
    assert_eq!(frame.color_type, png::ColorType::Rgba);
    assert_eq!((frame.width, frame.height), (720, 360));
    let ink_pixels = pixels[..frame.buffer_size()]
        .chunks_exact(4)
        .filter(|pixel| pixel[3] != 0 && pixel[..3].iter().any(|channel| *channel < 245))
        .count();
    assert!(
        ink_pixels > 100,
        "expected rendered CJK glyphs, got {ink_pixels} ink pixels"
    );

    let conflict = NativeOfficePdfiumLayoutRenderer::from_library_with_font_directory(
        &library,
        &font_hash,
        output.path(),
    )
    .await
    .unwrap_err();
    assert_eq!(conflict.code, "use.office.pdfium_font_directory_conflict");
}
