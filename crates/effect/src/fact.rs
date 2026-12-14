use std::io::{BufWriter, Write};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};

use crate::error::ActorError;

/// One immutable fact. `cause` is the transition key that wrote it, or `None`
/// when a caller method appended it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Fact {
    pub seq: u64,
    #[serde(rename = "type")]
    pub kind: String,
    pub key: String,
    pub cause: Option<String>,
    pub payload: Value,
}

#[derive(Debug, Clone, PartialEq)]
pub struct NewFact {
    pub kind: String,
    pub key: String,
    pub payload: Value,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LogCut {
    pub seq: u64,
    pub digest: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct FactDto {
    seq: u64,
    #[serde(rename = "type")]
    kind: String,
    key: String,
    cause: Option<String>,
    payload: Value,
}

pub fn parse_fact_json(value: &str) -> Result<Fact, ActorError> {
    let dto: FactDto =
        serde_json::from_str(value).map_err(|error| ActorError::Schema(error.to_string()))?;
    if dto.kind.is_empty() || dto.key.is_empty() {
        return Err(ActorError::Schema("type and key are required".into()));
    }
    Ok(Fact {
        seq: dto.seq,
        kind: dto.kind,
        key: dto.key,
        cause: dto.cause,
        payload: dto.payload,
    })
}

pub fn digest_facts(facts: &[Fact]) -> String {
    // Preserve the persisted digest framing. Valid JSON values and the
    // SHA-256 writer have no serialization or I/O failure path here.
    let mut writer = BufWriter::with_capacity(512, Sha256::new());
    for fact in facts {
        write!(
            writer,
            "{}{}{}{}",
            fact.seq,
            fact.kind,
            fact.key,
            fact.cause.as_deref().unwrap_or("")
        )
        .expect("writing metadata to SHA-256 cannot fail");
        serde_json::to_writer(&mut writer, &fact.payload)
            .expect("JSON values serialize into the infallible SHA-256 writer");
        writer
            .write_all(&[0xff])
            .expect("writing a delimiter to SHA-256 cannot fail");
    }
    let hasher = writer.into_inner().expect("flushing SHA-256 cannot fail");
    format!("{:x}", hasher.finalize())
}

pub fn cut_log(facts: &[Fact]) -> LogCut {
    LogCut {
        seq: facts.last().map(|fact| fact.seq).unwrap_or(0),
        digest: digest_facts(facts),
    }
}
