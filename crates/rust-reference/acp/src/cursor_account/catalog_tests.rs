use super::*;

#[test]
fn catalog_reuses_only_fresh_matching_model_metadata() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("目录 with spaces/models.json");
    let cache = || Some((path.clone(), "account-a".into()));
    let query = || {
        Ok(Some(
            r#"[{"modelId":"m1","displayName":"Example","token":"synthetic-secret"}]"#.into(),
        ))
    };
    assert_eq!(load_models(cache(), query)?[0].id, "m1");
    assert!(!std::fs::read_to_string(&path)?.contains("synthetic-secret"));
    assert_eq!(
        load_models(cache(), || panic!("unexpected CLI invocation"))?[0].name,
        "Example"
    );
    assert!(load_models(Some((path.clone(), "account-b".into())), || Ok(None))?.is_empty());
    std::fs::File::options()
        .write(true)
        .open(&path)?
        .set_modified(std::time::SystemTime::UNIX_EPOCH)?;
    assert!(load_models(cache(), || Ok(None))?.is_empty());
    std::fs::write(&path, "{")?;
    assert_eq!(load_models(cache(), query)?[0].id, "m1");
    Ok(())
}
