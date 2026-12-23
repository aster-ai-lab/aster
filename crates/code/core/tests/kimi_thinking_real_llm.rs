//! Opt-in contract check for Kimi Coding's configured protocol and Anthropic Messages.
//! Only synthetic inputs are sent. Never render a provider response or ACL.
use aster_core::llm::{
    create_client_with_config,
    structured::{generate_blocking, generate_streaming, StructuredMode, StructuredRequest},
    NonRetryableLlmError,
};
use serde_json::json;

#[tokio::test]
#[ignore = "requires ASTER_CONFIG and a configured kimi-01/k3.1-pro Kimi Coding account"]
async fn kimi_messages_structured_json() {
    check_kimi(true, false).await;
}

#[tokio::test]
#[ignore = "requires ASTER_CONFIG and a configured kimi-01/k3.1-pro Kimi Coding account"]
async fn kimi_streaming_structured_json() {
    check_kimi(true, true).await;
}

#[tokio::test]
#[ignore = "requires ASTER_CONFIG and a configured kimi-01/k3.1-pro Kimi Coding account"]
async fn kimi_configured_structured_json() {
    check_kimi(false, false).await;
}

#[tokio::test]
#[ignore = "requires ASTER_CONFIG and a configured kimi-01/k3.1-pro Kimi Coding account"]
async fn kimi_configured_streaming_structured_json() {
    check_kimi(false, true).await;
}

async fn check_kimi(messages: bool, stream: bool) {
    let path = std::env::var_os("ASTER_CONFIG").expect("set ASTER_CONFIG to the operator ACL");
    let Ok(config) = aster_core::CodeConfig::from_file(std::path::Path::new(&path)) else {
        panic!("cannot load operator ACL")
    };
    let mut settings = config
        .llm_config("kimi-01", "k3.1-pro")
        .expect("missing kimi-01/k3.1-pro");
    let url = settings.base_url.as_deref().expect("missing Coding URL");
    assert!(matches!(
        url.trim_end_matches('/'),
        "https://api.kimi.com/coding" | "https://api.kimi.com/coding/v1"
    ));
    if messages {
        settings.protocol = aster_core::config::ProviderProtocol::Anthropic;
    }
    let client = create_client_with_config(settings);
    let req = StructuredRequest {
        prompt: "Count the three items apple, pear, peach. Return count as an integer.".into(),
        schema: json!({"type":"object","required":["count"],"properties":{"count":{"type":"integer"}}}),
        schema_name: "count_items".into(),
        schema_description: None,
        system: None,
        mode: StructuredMode::Tool,
        max_repair_attempts: 1,
    };
    let result = tokio::time::timeout(std::time::Duration::from_secs(90), async {
        if stream {
            generate_streaming(client.as_ref(), &req, Box::new(|_| {})).await
        } else {
            generate_blocking(client.as_ref(), &req).await
        }
    })
    .await
    .expect("Kimi request timed out")
    .unwrap_or_else(|error| {
        let status = error
            .downcast_ref::<NonRetryableLlmError>()
            .and_then(|e| e.status());
        panic!("Kimi request failed (messages override={messages}, stream={stream}, HTTP status={status:?})")
    });
    assert_eq!(result.mode_used, StructuredMode::Prompt);
    assert!(result.object["count"] == 3);
}
