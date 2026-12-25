use super::*;
#[test]
fn surgical_removal_preserves_expressions_and_checks_revision() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("测试 settings.acl");
    let acl = r#"# before
default_model = "one/org/m"
providers "one" { api_key = env("NEVER_MATERIALIZE")
 models "org/m" { wrong = "}" } models "keep" {} }
providers "bad" { protocol = "unknown" }
providers "two" { api_key = "private-fixture" models "org/m" {} }
"#;
    std::fs::write(&path, acl).unwrap();
    let inspect = || provider_file(Some(&path), r#"{"action":"inspect"}"#).unwrap();
    let data = inspect();
    assert!(!data.to_string().contains("private-fixture"));
    assert_eq!(data["entries"][0]["invalidModels"], json!(["org/m"]));
    assert_eq!(data["entries"][1]["invalid"], true);
    let remove =
        json!({"action":"remove","provider":"one","model":"org/m","revision":data["revision"]})
            .to_string();
    provider_file(Some(&path), &remove).unwrap();
    assert!(provider_file(Some(&path), &remove).is_err());
    let expected = acl
        .replace("default_model = \"one/org/m\"", "")
        .replace("models \"org/m\" { wrong = \"}\" }", "");
    assert_eq!(std::fs::read_to_string(&path).unwrap(), expected);
    provider_file(
        Some(&path),
        &json!({"action":"remove","provider":"bad","revision":inspect()["revision"]}).to_string(),
    )
    .unwrap();
    assert_eq!(inspect()["entries"].as_array().unwrap().len(), 2);
    std::fs::write(&path, "default_model = [\"broken\"").unwrap();
    assert!(inspect()["line"].is_number());
    std::fs::write(&path, "# { comment\nproviders \"one\" { models \"foo\" {}").unwrap();
    assert_eq!(inspect()["line"], 2);
    assert!(super::super::load_provider_settings(dir.path(), Some(&path), &[], &[]).is_err());
    assert!(provider_file(Some(&path), &remove).is_err());
}
