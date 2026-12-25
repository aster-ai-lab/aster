use super::{digest_bytes, digest_json};

#[test]
fn streamed_json_preserves_the_digest_of_escaped_and_nested_data() {
    let payload = serde_json::json!({
        "messages": [
            { "text": "终端\n\\\"history".repeat(129), "turn": 1 },
            { "text": "resumed", "turn": 2 },
        ],
        "checkpoint": { "schema": 2, "complete": true, "parent": null },
    });
    let domain = "aster.test.session-snapshot.v1";
    let encoded = serde_json::to_vec(&payload).unwrap();
    assert_eq!(
        digest_json(domain, &payload).unwrap(),
        digest_bytes(domain, &encoded)
    );
}
