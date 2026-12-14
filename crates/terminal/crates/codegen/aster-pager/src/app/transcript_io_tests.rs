use super::{TranscriptOutput, WriteChunk, write_file};

#[test]
fn cancelled_transcript_keeps_the_previous_export() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("history 历史.md");
    std::fs::write(&path, "previous version").unwrap();
    let (send, chunks) = tokio::sync::mpsc::channel(2);
    send.try_send(WriteChunk::Text("unfinished".to_owned()))
        .ok()
        .unwrap();
    drop(send);

    let result = write_file(chunks, false, Some(path.clone())).unwrap();
    assert!(matches!(result, TranscriptOutput::Empty));
    assert_eq!(std::fs::read_to_string(path).unwrap(), "previous version");
    assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
}

#[test]
fn markdown_transcript_trims_only_trailing_whitespace() {
    let (send, chunks) = tokio::sync::mpsc::channel(4);
    for chunk in ["## User\n\n你好  \n\n", "## Assistant\n\nreply ", "\n  "] {
        assert!(send.try_send(WriteChunk::Text(chunk.to_owned())).is_ok());
    }
    assert!(send.try_send(WriteChunk::Finish).is_ok());

    let TranscriptOutput::Pager(pager) = write_file(chunks, false, None).unwrap() else {
        panic!("expected a private pager file");
    };
    let text = std::fs::read_to_string(pager.file.path()).unwrap();
    assert_eq!(text, "## User\n\n你好  \n\n## Assistant\n\nreply");
}
