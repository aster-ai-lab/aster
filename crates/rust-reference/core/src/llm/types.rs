//! Public types for the LLM module

use base64::{engine::general_purpose::STANDARD as BASE64_STANDARD, Engine as _};
use serde::{Deserialize, Serialize};
use std::io::Read;

/// Typed trust label for tool-result content at the value boundary (KRN-5).
///
/// Only [`ToolResultTrustV1::Trusted`] content may occupy an instruction-adjacent
/// position. Non-trusted content is model-visible data. Content that crossed an
/// external boundary ([`ToolResultTrustV1::External`]) requires redaction review
/// before prompt use; middleware fail-closes when that review bit is unset.
/// Workspace-produced data stays loadable without that gate.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ToolResultTrustV1 {
    /// Produced or cryptographically verified by the host runtime itself.
    Trusted,
    /// Produced inside the governed workspace boundary by local tools.
    #[default]
    WorkspaceData,
    /// Crossed an external boundary (web, MCP, download).
    External,
}

impl ToolResultTrustV1 {
    /// Whether this content may occupy an instruction-adjacent position.
    pub const fn may_instruct(self) -> bool {
        matches!(self, Self::Trusted)
    }

    /// Whether redaction/egress review must run before prompt use.
    ///
    /// Matches the model-middleware trust gate: only
    /// [`ToolResultTrustV1::External`] fails closed without
    /// `redaction_reviewed`.
    pub const fn requires_redaction_review(self) -> bool {
        matches!(self, Self::External)
    }
}

/// Maximum bytes loaded by [`Attachment::from_file`].
pub const MAX_ATTACHMENT_BYTES: usize = 16 * 1024 * 1024;

/// A string wrapper that redacts its value in Debug and Display output.
/// Prevents API keys from leaking into logs and error messages.
#[derive(Clone, Default)]
pub struct SecretString {
    value: String,
    pub(crate) account_source: Option<crate::config::AccountImport>,
}

impl SecretString {
    pub fn new(s: impl Into<String>) -> Self {
        Self {
            value: s.into(),
            account_source: None,
        }
    }

    /// Access the secret value (use sparingly — only for HTTP headers)
    pub fn expose(&self) -> &str {
        &self.value
    }
}

impl std::fmt::Debug for SecretString {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "[REDACTED]")
    }
}

impl std::fmt::Display for SecretString {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "[REDACTED]")
    }
}

impl From<String> for SecretString {
    fn from(s: String) -> Self {
        Self::new(s)
    }
}

impl From<&str> for SecretString {
    fn from(s: &str) -> Self {
        Self::new(s)
    }
}

impl From<&String> for SecretString {
    fn from(s: &String) -> Self {
        Self::new(s)
    }
}

/// Tool definition for LLM
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ToolDefinition {
    pub name: String,
    pub description: String,
    pub parameters: serde_json::Value, // JSON Schema
}

/// Project a tool's JSON Schema for the LLM wire without non-functional
/// documentation `examples`, empty `"required": []` arrays, or pure
/// local-validation constraints (`additionalProperties: false`, trivial
/// `minLength: 1` / `minItems: 1`, and high anti-DoS/overflow ceilings),
/// while keeping `Tool::parameters()` intact for strict local validation.
pub(crate) fn wire_tool_parameters(parameters: &serde_json::Value) -> serde_json::Value {
    ToolSchemaProjection::Standard.schema(parameters)
}

/// Project DeepSeek Chat Completions tool hints while retaining the original
/// schema at the host. Structured output keeps its machine-readable bounds.
pub(crate) fn wire_tool_parameters_deepseek(
    parameters: &serde_json::Value,
    compact: bool,
) -> serde_json::Value {
    let mut projected = ToolSchemaProjection::DeepSeek { compact }.schema(parameters);
    if let Some(fields) = projected.as_object_mut().filter(|fields| {
        compact
            && fields.get("type").and_then(serde_json::Value::as_str) == Some("object")
            && fields
                .get("properties")
                .and_then(serde_json::Value::as_object)
                .is_some_and(|properties| !properties.is_empty())
    }) {
        // A native function's named arguments already describe an object.
        fields.retain(|name, _| name != "type");
    }
    projected
}

/// Variant for providers whose native `parametersJsonSchema` enforces closed
/// objects on the wire (`additionalProperties: false`).
pub(crate) fn wire_tool_parameters_preserving_closed_objects(
    parameters: &serde_json::Value,
) -> serde_json::Value {
    ToolSchemaProjection::ClosedObjects.schema(parameters)
}

#[derive(Clone, Copy)]
enum ToolSchemaProjection {
    Standard,
    DeepSeek { compact: bool },
    ClosedObjects,
}

impl ToolSchemaProjection {
    fn schema(self, schema: &serde_json::Value) -> serde_json::Value {
        use serde_json::Value;

        let Value::Object(fields) = schema else {
            return schema.clone();
        };
        let implied_string_type = matches!(self, Self::DeepSeek { .. })
            && fields.get("type").and_then(Value::as_str) == Some("string")
            && (fields.get("const").is_some_and(Value::is_string)
                || fields
                    .get("enum")
                    .and_then(Value::as_array)
                    .is_some_and(|values| {
                        !values.is_empty() && values.iter().all(Value::is_string)
                    }));
        let mut projected = serde_json::Map::with_capacity(fields.len());
        for (keyword, value) in fields {
            if match keyword.as_str() {
                "examples" => true,
                "required" => value.as_array().is_some_and(Vec::is_empty),
                "additionalProperties" => {
                    !matches!(self, Self::ClosedObjects) && value.as_bool() == Some(false)
                }
                "minLength" | "minItems" => value.as_u64() == Some(1),
                "maxLength" => value.as_u64().is_some_and(|n| n >= 128),
                "maximum" => value.as_u64().is_some_and(|n| n >= 1_000_000),
                "type" => implied_string_type,
                _ => false,
            } {
                continue;
            }
            // The keys of schema maps are application names. Instance values
            // (enum, const, default) and extension keywords are opaque data.
            let value = match (keyword.as_str(), value) {
                (
                    "properties" | "patternProperties" | "$defs" | "definitions"
                    | "dependentSchemas" | "dependencies",
                    Value::Object(children),
                ) => Value::Object(
                    children
                        .iter()
                        .map(|(name, child)| (name.clone(), self.schema(child)))
                        .collect(),
                ),
                ("allOf" | "anyOf" | "oneOf" | "prefixItems" | "items", Value::Array(children)) => {
                    Value::Array(children.iter().map(|child| self.schema(child)).collect())
                }
                (
                    "items"
                    | "additionalItems"
                    | "additionalProperties"
                    | "unevaluatedProperties"
                    | "unevaluatedItems"
                    | "contains"
                    | "propertyNames"
                    | "not"
                    | "if"
                    | "then"
                    | "else"
                    | "contentSchema",
                    _,
                ) => self.schema(value),
                _ => value.clone(),
            };
            projected.insert(keyword.clone(), value);
        }
        if matches!(self, Self::DeepSeek { compact: true }) {
            compact_deepseek_bounds(&mut projected);
        }
        Value::Object(projected)
    }
}

fn compact_deepseek_bounds(fields: &mut serde_json::Map<String, serde_json::Value>) {
    use serde_json::Value;

    let (lower, upper, unit) = match fields.get("type").and_then(Value::as_str) {
        Some("integer" | "number") => ("minimum", "maximum", ""),
        Some("array") => ("minItems", "maxItems", " items"),
        Some("string") => ("minLength", "maxLength", " chars"),
        _ => return,
    };
    let min = fields.get(lower);
    let max = fields.get(upper);
    if min
        .into_iter()
        .chain(max)
        .any(|bound| !bound.is_u64() && !(unit.is_empty() && bound.is_i64()))
    {
        return;
    }
    let range = match (min, max) {
        (Some(min), Some(max)) => format!("{min}–{max}{unit}"),
        (Some(min), None) => format!("≥{min}{unit}"),
        (None, Some(max)) => format!("≤{max}{unit}"),
        (None, None) => return,
    };
    let description = match fields.get("description") {
        Some(Value::String(text)) if !text.is_empty() => format!("{text} ({range})"),
        Some(Value::String(_)) | None => range,
        Some(_) => return,
    };
    fields.retain(|name, _| name != lower && name != upper);
    fields.insert("description".into(), Value::String(description));
}

/// Image attachment for multi-modal messages.
///
/// Supports JPEG, PNG, GIF, and WebP. Bytes are shared via [`Arc`] so message
/// rebuilds and request clones do not multiply pixel copies. Base64 is produced
/// once per attachment (shared across clones) when building wire content —
/// never stored in the fact log.
#[derive(Debug, Clone)]
pub struct Attachment {
    /// Raw image bytes (shared).
    pub data: std::sync::Arc<[u8]>,
    /// MIME type (e.g., `"image/jpeg"`, `"image/png"`)
    pub media_type: String,
    /// Lazily encoded base64, shared with every clone of this attachment.
    base64: std::sync::Arc<std::sync::OnceLock<std::sync::Arc<str>>>,
}

impl Attachment {
    /// Create an attachment from raw bytes and media type.
    pub fn new(data: impl Into<std::sync::Arc<[u8]>>, media_type: impl Into<String>) -> Self {
        Self {
            data: data.into(),
            media_type: media_type.into(),
            base64: std::sync::Arc::new(std::sync::OnceLock::new()),
        }
    }

    /// Create a JPEG attachment.
    pub fn jpeg(data: impl Into<std::sync::Arc<[u8]>>) -> Self {
        Self::new(data, "image/jpeg")
    }

    /// Create a PNG attachment.
    pub fn png(data: impl Into<std::sync::Arc<[u8]>>) -> Self {
        Self::new(data, "image/png")
    }

    /// Create a GIF attachment.
    pub fn gif(data: impl Into<std::sync::Arc<[u8]>>) -> Self {
        Self::new(data, "image/gif")
    }

    /// Create a WebP attachment.
    pub fn webp(data: impl Into<std::sync::Arc<[u8]>>) -> Self {
        Self::new(data, "image/webp")
    }

    /// Read an attachment and prefer a supported image signature to the
    /// case-insensitive filename extension when choosing the media type.
    pub fn from_file(path: impl AsRef<std::path::Path>) -> std::io::Result<Self> {
        let path = path.as_ref();
        let file = std::fs::File::open(path)?;
        if file.metadata()?.len() > MAX_ATTACHMENT_BYTES as u64 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("attachment exceeds the {MAX_ATTACHMENT_BYTES}-byte limit"),
            ));
        }
        // Use the opened handle and a +1 sentinel so concurrent file growth
        // cannot bypass the bound after the metadata check.
        let mut data = Vec::new();
        file.take(MAX_ATTACHMENT_BYTES as u64 + 1)
            .read_to_end(&mut data)?;
        if data.len() > MAX_ATTACHMENT_BYTES {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("attachment exceeds the {MAX_ATTACHMENT_BYTES}-byte limit"),
            ));
        }
        let media_type =
            media_type_for_attachment(path, &data).unwrap_or("application/octet-stream");
        Ok(Self::new(data, media_type))
    }

    /// Return the base64-encoded data (allocates a fresh [`String`]).
    pub fn base64_data(&self) -> String {
        self.base64_shared().as_ref().to_owned()
    }

    /// Shared base64 view — encode at most once for this attachment lineage.
    pub fn base64_shared(&self) -> std::sync::Arc<str> {
        std::sync::Arc::clone(self.base64.get_or_init(|| {
            std::sync::Arc::<str>::from(BASE64_STANDARD.encode(self.data.as_ref()))
        }))
    }

    /// Convert to a `ContentBlock::Image`.
    pub fn to_content_block(&self) -> ContentBlock {
        ContentBlock::Image {
            source: ImageSource {
                source_type: "base64".to_string(),
                media_type: self.media_type.clone(),
                data: self.base64_shared(),
            },
        }
    }
}

pub(crate) fn media_type_for_attachment(
    path: &std::path::Path,
    data: &[u8],
) -> Option<&'static str> {
    media_type_from_magic(data).or_else(|| media_type_from_extension(path))
}

pub(crate) fn media_type_from_extension(path: &std::path::Path) -> Option<&'static str> {
    match path
        .extension()
        .and_then(|ext| ext.to_str())
        .map(|ext| ext.to_ascii_lowercase())
        .as_deref()
    {
        Some("jpg" | "jpeg") => Some("image/jpeg"),
        Some("png") => Some("image/png"),
        Some("gif") => Some("image/gif"),
        Some("webp") => Some("image/webp"),
        _ => None,
    }
}

fn media_type_from_magic(data: &[u8]) -> Option<&'static str> {
    const PNG: &[u8] = &[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];
    if data.starts_with(PNG) {
        return Some("image/png");
    }
    if data.starts_with(&[0xFF, 0xD8, 0xFF]) {
        return Some("image/jpeg");
    }
    if data.starts_with(b"GIF87a") || data.starts_with(b"GIF89a") {
        return Some("image/gif");
    }
    if data.len() >= 12 && data.starts_with(b"RIFF") && &data[8..12] == b"WEBP" {
        return Some("image/webp");
    }
    None
}

/// Image source for the `ContentBlock::Image` variant.
///
/// Matches the Anthropic API format:
/// `{"type": "base64", "media_type": "image/jpeg", "data": "..."}`
///
/// `data` is shared [`Arc<str>`] so cloning a [`Message`] does not reallocate
/// the base64 payload.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ImageSource {
    #[serde(rename = "type")]
    pub source_type: String,
    pub media_type: String,
    pub data: std::sync::Arc<str>,
}

impl ImageSource {
    /// Build a base64 image source from raw bytes (encodes once into a shared string).
    pub fn from_bytes(data: impl AsRef<[u8]>, media_type: impl Into<String>) -> Self {
        Self {
            source_type: "base64".to_string(),
            media_type: media_type.into(),
            data: std::sync::Arc::<str>::from(BASE64_STANDARD.encode(data.as_ref())),
        }
    }
}

/// Content within a tool result — either text or an image.
///
/// Anthropic's tool_result content supports an array of text/image blocks.
/// This enum models that for multi-modal tool output.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum ToolResultContent {
    #[serde(rename = "text")]
    Text { text: String },
    #[serde(rename = "image")]
    Image { source: ImageSource },
}

/// Message content types
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type")]
pub enum ContentBlock {
    #[serde(rename = "text")]
    Text { text: String },
    #[serde(rename = "image")]
    Image { source: ImageSource },
    #[serde(rename = "tool_use")]
    ToolUse {
        id: String,
        name: String,
        input: serde_json::Value,
    },
    /// Native replay state; omitted from product text and tool execution.
    #[serde(rename = "gemini_state")]
    GeminiState { state: super::GeminiState },
    #[serde(rename = "tool_result")]
    ToolResult {
        tool_use_id: String,
        content: ToolResultContentField,
        is_error: Option<bool>,
        /// Prompt-boundary trust label. Absent legacy payloads default to
        /// [`ToolResultTrustV1::WorkspaceData`]. Provider adapters must not
        /// forward this field on the wire.
        #[serde(default, skip_serializing_if = "tool_result_trust_is_default")]
        trust: ToolResultTrustV1,
        /// Set after governed sanitization (or for host-authored Trusted
        /// results). External results require this before model admission.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        redaction_reviewed: bool,
    },
}

fn tool_result_trust_is_default(trust: &ToolResultTrustV1) -> bool {
    *trust == ToolResultTrustV1::WorkspaceData
}

/// The `content` field of a `ToolResult` block.
///
/// Anthropic accepts either a plain string or an array of content blocks
/// (text + image). We use an untagged enum so that plain-string tool results
/// (the common case) serialize as `"content": "..."` and multi-modal results
/// serialize as `"content": [{"type":"text","text":"..."},{"type":"image",...}]`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(untagged)]
pub enum ToolResultContentField {
    /// Plain text content (backward-compatible default).
    Text(String),
    /// Array of text and/or image blocks (multi-modal tool output).
    Blocks(Vec<ToolResultContent>),
}

impl ToolResultContentField {
    /// Extract the text content as a string reference.
    ///
    /// For `Text`, returns the inner string. For `Blocks`, concatenates
    /// all text blocks.
    pub fn as_text(&self) -> String {
        match self {
            Self::Text(s) => s.clone(),
            Self::Blocks(blocks) => blocks
                .iter()
                .filter_map(|b| {
                    if let ToolResultContent::Text { text } = b {
                        Some(text.as_str())
                    } else {
                        None
                    }
                })
                .collect::<Vec<_>>()
                .join("\n"),
        }
    }
}

impl From<String> for ToolResultContentField {
    fn from(s: String) -> Self {
        Self::Text(s)
    }
}

impl From<&str> for ToolResultContentField {
    fn from(s: &str) -> Self {
        Self::Text(s.to_string())
    }
}

impl PartialEq<&str> for ToolResultContentField {
    fn eq(&self, other: &&str) -> bool {
        match self {
            Self::Text(s) => s == *other,
            _ => false,
        }
    }
}

impl PartialEq<str> for ToolResultContentField {
    fn eq(&self, other: &str) -> bool {
        match self {
            Self::Text(s) => s == other,
            _ => false,
        }
    }
}

/// Whether a message belongs in the product transcript or only on the model wire.
///
/// Product transcript shows what a human authored (and ordinary assistant/tool
/// chrome). Wire-only messages are runtime steering for the model — plan
/// kickoffs, continuations, compaction summaries, repair prompts — and must not
/// appear as user bubbles.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TranscriptVisibility {
    /// Included in the product-facing transcript.
    #[default]
    Product,
    /// Model-wire only; omitted from product transcript export.
    Wire,
}

impl TranscriptVisibility {
    pub const fn is_product(self) -> bool {
        matches!(self, Self::Product)
    }

    pub const fn is_wire(self) -> bool {
        matches!(self, Self::Wire)
    }

    /// Serde `skip_serializing_if` callback (receives `&Self`).
    #[allow(clippy::trivially_copy_pass_by_ref)]
    pub fn is_product_ref(visibility: &Self) -> bool {
        visibility.is_product()
    }
}

/// Message in conversation
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Message {
    pub role: String,
    pub content: Vec<ContentBlock>,
    /// Reasoning/thinking content from models like kimi-k2.5, DeepSeek-R1.
    /// Stored so it can be sent back in conversation history.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reasoning_content: Option<String>,
    /// Optional product-facing text when `content` carries a richer model-wire
    /// prompt (composed context, planner chrome). LLM providers still read
    /// `content`; Desktop/export uses this when present.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transcript_text: Option<String>,
    /// Defaults to [`TranscriptVisibility::Product`] for backward-compatible
    /// snapshots that predate this field.
    #[serde(default, skip_serializing_if = "TranscriptVisibility::is_product_ref")]
    pub transcript_visibility: TranscriptVisibility,
}

impl Message {
    fn plain(role: impl Into<String>, text: &str) -> Self {
        Self {
            role: role.into(),
            content: vec![ContentBlock::Text {
                text: text.to_string(),
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: TranscriptVisibility::Product,
        }
    }

    /// Product-visible user message (human-authored or ordinary user turn).
    pub fn user(text: &str) -> Self {
        Self::plain("user", text)
    }

    /// Model-wire user steering that must not appear as a product user bubble.
    pub fn user_wire(text: &str) -> Self {
        let mut message = Self::plain("user", text);
        message.transcript_visibility = TranscriptVisibility::Wire;
        message
    }

    /// Persist model-wire `content` while keeping a separate product transcript
    /// string for UI export (composed / planner prompts).
    pub fn user_for_model_with_transcript(model_text: &str, transcript_text: &str) -> Self {
        let model = model_text.trim();
        let transcript = transcript_text.trim();
        let mut message = Self::plain("user", model);
        if !transcript.is_empty() && transcript != model {
            message.transcript_text = Some(transcript.to_string());
        }
        message
    }

    /// A plain-text assistant message. Used e.g. to mark a host-cancelled turn
    /// in committed history so role alternation stays valid for the next turn.
    pub fn assistant(text: &str) -> Self {
        Self::plain("assistant", text)
    }

    /// Model-wire assistant output that must not appear in the product transcript
    /// (runtime steering / side-path chrome — not ordinary address replies).
    pub fn assistant_wire(text: &str) -> Self {
        let mut message = Self::plain("assistant", text);
        message.transcript_visibility = TranscriptVisibility::Wire;
        message
    }

    /// Create a user message with text and image attachments.
    pub fn user_with_attachments(text: &str, attachments: &[Attachment]) -> Self {
        let image_only = !attachments.is_empty() && text.trim().is_empty();
        let mut content: Vec<ContentBlock> =
            attachments.iter().map(|a| a.to_content_block()).collect();
        // Image-capable providers can still reject an empty text part.
        content.push(ContentBlock::Text {
            text: if image_only { "[Image]" } else { text }.to_string(),
        });
        Self {
            role: "user".to_string(),
            content,
            reasoning_content: None,
            transcript_text: image_only.then(|| text.to_string()),
            transcript_visibility: TranscriptVisibility::Product,
        }
    }

    pub fn tool_result(tool_use_id: &str, content: &str, is_error: bool) -> Self {
        Self::tool_result_with_trust(
            tool_use_id,
            content,
            is_error,
            ToolResultTrustV1::WorkspaceData,
            false,
        )
    }

    /// Host-authored tool result (guards, control-plane errors).
    pub fn tool_result_trusted(tool_use_id: &str, content: &str, is_error: bool) -> Self {
        Self::tool_result_with_trust(
            tool_use_id,
            content,
            is_error,
            ToolResultTrustV1::Trusted,
            true,
        )
    }

    pub fn tool_result_with_trust(
        tool_use_id: &str,
        content: &str,
        is_error: bool,
        trust: ToolResultTrustV1,
        redaction_reviewed: bool,
    ) -> Self {
        Self {
            role: "user".to_string(),
            content: vec![ContentBlock::ToolResult {
                tool_use_id: tool_use_id.to_string(),
                content: ToolResultContentField::Text(content.to_string()),
                is_error: Some(is_error),
                trust,
                redaction_reviewed,
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: TranscriptVisibility::Product,
        }
    }

    /// Create a tool result message with multi-modal content (text + images).
    pub fn tool_result_with_images(
        tool_use_id: &str,
        text: &str,
        images: &[Attachment],
        is_error: bool,
    ) -> Self {
        Self::tool_result_with_images_and_trust(
            tool_use_id,
            text,
            images,
            is_error,
            ToolResultTrustV1::WorkspaceData,
            false,
        )
    }

    pub fn tool_result_with_images_and_trust(
        tool_use_id: &str,
        text: &str,
        images: &[Attachment],
        is_error: bool,
        trust: ToolResultTrustV1,
        redaction_reviewed: bool,
    ) -> Self {
        let mut blocks: Vec<ToolResultContent> = vec![ToolResultContent::Text {
            text: text.to_string(),
        }];
        for img in images {
            blocks.push(ToolResultContent::Image {
                source: ImageSource {
                    source_type: "base64".to_string(),
                    media_type: img.media_type.clone(),
                    data: img.base64_shared(),
                },
            });
        }
        Self {
            role: "user".to_string(),
            content: vec![ContentBlock::ToolResult {
                tool_use_id: tool_use_id.to_string(),
                content: ToolResultContentField::Blocks(blocks),
                is_error: Some(is_error),
                trust,
                redaction_reviewed,
            }],
            reasoning_content: None,
            transcript_text: None,
            transcript_visibility: TranscriptVisibility::Product,
        }
    }

    pub fn is_product_transcript(&self) -> bool {
        self.transcript_visibility.is_product()
    }

    /// Text the product UI should show for this message.
    pub fn transcript_display_text(&self) -> String {
        if let Some(text) = self
            .transcript_text
            .as_deref()
            .map(str::trim)
            .filter(|text| !text.is_empty())
        {
            return text.to_string();
        }
        self.text()
    }

    /// Extract text content from message
    pub fn text(&self) -> String {
        self.content
            .iter()
            .filter_map(|block| {
                if let ContentBlock::Text { text } = block {
                    Some(text.clone())
                } else {
                    None
                }
            })
            .collect::<Vec<_>>()
            .join("")
    }

    /// Extract tool calls from message
    pub fn tool_calls(&self) -> Vec<ToolCall> {
        self.content
            .iter()
            .filter_map(|block| {
                if let ContentBlock::ToolUse { id, name, input } = block {
                    Some(ToolCall {
                        id: id.clone(),
                        name: name.clone(),
                        args: input.clone(),
                    })
                } else {
                    None
                }
            })
            .collect()
    }
}

/// LLM response
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LlmResponseMeta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub response_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub response_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub response_object: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub first_token_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LlmResponse {
    pub message: Message,
    pub usage: TokenUsage,
    pub stop_reason: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub token_logprobs: Vec<TokenLogProb>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub meta: Option<LlmResponseMeta>,
}

impl LlmResponse {
    pub(crate) fn output_truncated(&self) -> bool {
        matches!(
            self.stop_reason.as_deref(),
            Some("length") | Some("max_tokens")
        )
    }

    /// Get text content
    pub fn text(&self) -> String {
        self.message.text()
    }

    /// Get tool calls
    pub fn tool_calls(&self) -> Vec<ToolCall> {
        self.message.tool_calls()
    }
}

/// Token usage statistics
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct TokenUsage {
    /// Full input, including any reported cache reads and writes.
    pub prompt_tokens: usize,
    pub completion_tokens: usize,
    pub total_tokens: usize,
    /// Cache-read subset already included in `prompt_tokens`.
    pub cache_read_tokens: Option<usize>,
    /// Cache-write subset already included in `prompt_tokens`.
    pub cache_write_tokens: Option<usize>,
}

impl TokenUsage {
    pub(crate) fn accumulate(&mut self, usage: &Self) {
        self.prompt_tokens = self.prompt_tokens.saturating_add(usage.prompt_tokens);
        self.completion_tokens = self
            .completion_tokens
            .saturating_add(usage.completion_tokens);
        self.total_tokens = self.total_tokens.saturating_add(usage.total_tokens);
        self.cache_read_tokens =
            accumulate_optional_usage(self.cache_read_tokens, usage.cache_read_tokens);
        self.cache_write_tokens =
            accumulate_optional_usage(self.cache_write_tokens, usage.cache_write_tokens);
    }
}

fn accumulate_optional_usage(left: Option<usize>, right: Option<usize>) -> Option<usize> {
    match (left, right) {
        (None, None) => None,
        (left, right) => Some(
            left.unwrap_or_default()
                .saturating_add(right.unwrap_or_default()),
        ),
    }
}

/// Token-level log probability emitted by an OpenAI-compatible backend.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TokenLogProb {
    pub token: String,
    pub logprob: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes: Option<Vec<u8>>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub top_logprobs: Vec<TopTokenLogProb>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TopTokenLogProb {
    pub token: String,
    pub logprob: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bytes: Option<Vec<u8>>,
}

/// Tool call from LLM
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ToolCall {
    pub id: String,
    pub name: String,
    pub args: serde_json::Value,
}

/// Streaming event from LLM
#[allow(clippy::large_enum_variant)]
#[derive(Debug, Clone)]
pub enum StreamEvent {
    /// Text content delta
    TextDelta(String),
    /// Reasoning/thinking delta (for models like kimi, deepseek that use reasoning_content)
    ReasoningDelta(String),
    /// Tool use started (id, name)
    ToolUseStart { id: String, name: String },
    /// Tool use input delta. `id` is present when the provider exposes the
    /// authoritative call id for interleaved parallel tool arguments.
    ToolUseInputDelta { id: Option<String>, delta: String },
    /// Response complete
    Done(LlmResponse),
}
