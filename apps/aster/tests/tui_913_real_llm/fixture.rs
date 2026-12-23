//! Client-side expectations for the pinned test input and the public digest
//! format. These checks must work before either ACP implementation runs.
use aster_acl::{Block, Document, Value};
use serde::Serialize;
use sha2::{Digest, Sha256};

pub(super) fn digest_bytes(domain: &str, input: &[u8]) -> String {
    let result = Sha256::new_with_prefix(domain)
        .chain_update([0])
        .chain_update(input)
        .finalize();
    format!("sha256:{result:x}")
}

pub(super) fn digest_json<T: Serialize>(
    domain: &str,
    value: &T,
) -> Result<String, serde_json::Error> {
    serde_json::to_vec(value).map(|encoded| digest_bytes(domain, &encoded))
}

pub(super) fn validate_digest(value: &str) -> Result<(), &'static str> {
    let hex = value.strip_prefix("sha256:").ok_or("digest domain")?;
    (hex.len() == 64
        && hex
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()))
    .then_some(())
    .ok_or("digest spelling")
}

fn literal(input: &Value) -> Option<String> {
    match input {
        Value::String(text) => Some(text.clone()),
        Value::Call(name, args) if name == "env" => std::env::var(literal(args.first()?)?).ok(),
        _ => None,
    }
}

pub(super) fn default_model(document: &Document) -> Option<String> {
    document
        .blocks
        .iter()
        .rev()
        .filter(|b| b.name == "default_model")
        .find_map(|b| {
            b.labels
                .first()
                .cloned()
                .or_else(|| b.attributes.get("default_model").and_then(literal))
        })
}

pub(super) fn display_name(document: &Document, provider: &str, model: &str) -> Option<String> {
    let named = |block: &Block, kind: &str, label: &str| {
        block.name == kind && block.labels.first().is_some_and(|value| value == label)
    };
    let p = document
        .blocks
        .iter()
        .find(|b| named(b, "providers", provider))?;
    let m = p.blocks.iter().find(|b| named(b, "models", model))?;
    literal(m.attributes.get("name")?)
}

pub(super) fn redactions(document: &Document) -> Vec<String> {
    let mut values = Vec::new();
    for p in document.blocks.iter().filter(|b| b.name == "providers") {
        for section in std::iter::once(p).chain(p.blocks.iter().filter(|b| b.name == "models")) {
            for key in ["api_key", "apiKey", "base_url", "baseUrl"] {
                values.extend(section.attributes.get(key).and_then(literal));
            }
            if let Some(Value::Object(headers)) = section.attributes.get("headers") {
                values.extend(headers.iter().filter_map(|(_, value)| literal(value)));
            }
        }
    }
    // Redact longer strings before their prefixes.
    values.sort_by_key(|s| std::cmp::Reverse(s.len()));
    values.dedup();
    values
}

#[test]
fn fixture_uses_the_wire_digest_and_rejects_noncanonical_hex() {
    let json = serde_json::json!({"text": "桌", "x": 7});
    let hash = digest_json("aster.test.digest.v1", &json).unwrap();
    assert_eq!(
        hash,
        "sha256:10b7a987c69586dfffc623a35376db7f5dc8725fda7b9fd90321c48057e668c8"
    );
    assert!(validate_digest(&hash).is_ok());
    assert!(validate_digest(&hash[..70]).is_err());
    assert!(validate_digest(&hash.replace("b", "B")).is_err());
    assert!(validate_digest(&hash[7..]).is_err());
}

#[test]
fn client_fixture_covers_provider_and_model_credentials() {
    let d = aster_acl::parse_acl(
        r#"
        default_model = "host/group/model"
        providers "host" {
          api_key = "example-provider"
          base_url = "https://example.invalid"
          headers = { "X-A" = "fixture-a" }
          models "group/model" {
            apiKey = "example-model"
            baseUrl = "https://example.invalid/v1"
            headers = { "X-B" = "fixture-b" }
            name = "Test label"
          }
        }
    "#,
    )
    .unwrap();
    assert_eq!(default_model(&d).as_deref(), Some("host/group/model"));
    assert_eq!(
        display_name(&d, "host", "group/model").as_deref(),
        Some("Test label")
    );
    let redactions = redactions(&d);
    for marker in [
        "example-provider",
        "example-model",
        "fixture-a",
        "fixture-b",
        "https://example.invalid",
        "https://example.invalid/v1",
    ] {
        assert!(redactions.iter().any(|s| s == marker));
    }
}
