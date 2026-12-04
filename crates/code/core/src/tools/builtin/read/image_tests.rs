use super::{ReadTool, Tool, ToolContext};

#[tokio::test]
async fn image_read_declares_the_signature_and_preserves_the_file() {
    let root = tempfile::tempdir().unwrap();
    let bytes = b"RIFF\0\0\0\0WEBP";
    let path = root.path().join("截图.png");
    std::fs::write(&path, bytes).unwrap();
    let ctx = ToolContext::new(root.path().to_path_buf());

    let output = ReadTool
        .execute(&serde_json::json!({"file_path": "截图.png"}), &ctx)
        .await
        .unwrap();

    assert!(output.success, "{}", output.content);
    assert_eq!(output.images.len(), 1);
    assert_eq!(output.images[0].media_type, "image/webp");
    assert_eq!(output.images[0].data.as_ref(), bytes);
    assert_eq!(output.metadata.unwrap()["media_type"], "image/webp");
    assert_eq!(std::fs::read(&path).unwrap(), bytes);
}
