//! Host-authorized reconciliation of unresolved tool/background obligations.
//!
//! This contract records an explicit operator acknowledgment of the current
//! workspace state on the session's immutable fact log. Models never have a
//! tool that can emit this fact; only an explicit host/operator action can.
//! Historical uncertainty facts remain intact in the log for auditability.

use aster_effect::{Fact, NewFact};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use thiserror::Error;

use crate::session_checkpoint::canonical_identity_digest;

pub(crate) const EFFECT_RECONCILED_FACT_KIND: &str = "effect.reconciled";
const EFFECT_RECONCILED_SCHEMA: &str = "aster.code.effect-reconciled.v1";
const EFFECT_RECONCILED_IDENTITY_DOMAIN: &str = "aster.code.effect-reconciled.identity.v1";
const MAX_OBLIGATION_KEY_BYTES: usize = 512;

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub(crate) enum EffectReconciledError {
    #[error("effect_reconciled_invalid: {0}")]
    Invalid(String),
    #[error("effect_reconciled_schema_unsupported: {0}")]
    SchemaUnsupported(String),
}

impl EffectReconciledError {
    pub(crate) const fn code(&self) -> &'static str {
        match self {
            Self::Invalid(_) => "effect_reconciled_invalid",
            Self::SchemaUnsupported(_) => "effect_reconciled_schema_unsupported",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ReconciliationOperatorActionV1 {
    UserAcknowledgedWorkspaceState,
}

impl ReconciliationOperatorActionV1 {
    pub(crate) fn parse(value: &str) -> Result<Self, EffectReconciledError> {
        match value {
            "user_acknowledged_workspace_state" => Ok(Self::UserAcknowledgedWorkspaceState),
            _ => Err(EffectReconciledError::Invalid(format!(
                "ReconciliationOperatorActionV1 refuses {value:?}; expected [user_acknowledged_workspace_state]"
            ))),
        }
    }

    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            Self::UserAcknowledgedWorkspaceState => "user_acknowledged_workspace_state",
        }
    }
}

impl Serialize for ReconciliationOperatorActionV1 {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(self.as_str())
    }
}

impl<'de> Deserialize<'de> for ReconciliationOperatorActionV1 {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let value = String::deserialize(deserializer)?;
        Self::parse(&value).map_err(serde::de::Error::custom)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct EffectReconciledV1 {
    schema: String,
    session_id: String,
    thread_id: String,
    operator_action: ReconciliationOperatorActionV1,
    reconciled_obligations: Vec<String>,
    workspace_digest: String,
    reconciled_at_ms: u64,
}

impl EffectReconciledV1 {
    pub(crate) fn new(
        session_id: &str,
        thread_id: &str,
        mut obligations: Vec<String>,
        workspace_digest: String,
        reconciled_at_ms: u64,
    ) -> Result<Self, EffectReconciledError> {
        obligations.sort();
        obligations.dedup();
        let value = Self {
            schema: EFFECT_RECONCILED_SCHEMA.into(),
            session_id: session_id.into(),
            thread_id: thread_id.into(),
            operator_action: ReconciliationOperatorActionV1::UserAcknowledgedWorkspaceState,
            reconciled_obligations: obligations,
            workspace_digest,
            reconciled_at_ms,
        };
        value.validate()?;
        Ok(value)
    }

    fn validate(&self) -> Result<(), EffectReconciledError> {
        if self.schema != EFFECT_RECONCILED_SCHEMA {
            return Err(EffectReconciledError::SchemaUnsupported(
                self.schema.clone(),
            ));
        }
        if self.session_id.trim().is_empty() {
            return Err(EffectReconciledError::Invalid(
                "session_id must not be empty".into(),
            ));
        }
        if self.thread_id != super::thread_for_session(&self.session_id) {
            return Err(EffectReconciledError::Invalid(
                "thread_id must match session_id".into(),
            ));
        }
        if self.reconciled_obligations.is_empty() {
            return Err(EffectReconciledError::Invalid(
                "reconciled_obligations must not be empty".into(),
            ));
        }
        if self.reconciled_obligations.len() > aster_effect::MAX_TOOL_EFFECT_PATHS {
            return Err(EffectReconciledError::Invalid(
                "reconciled_obligations exceeds MAX_TOOL_EFFECT_PATHS".into(),
            ));
        }
        let mut previous: Option<&str> = None;
        for key in &self.reconciled_obligations {
            if key.trim().is_empty() || key.len() > MAX_OBLIGATION_KEY_BYTES {
                return Err(EffectReconciledError::Invalid(
                    "obligation key must be nonempty and bounded".into(),
                ));
            }
            if previous.is_some_and(|prev| prev >= key.as_str()) {
                return Err(EffectReconciledError::Invalid(
                    "reconciled_obligations must be strictly sorted and deduplicated".into(),
                ));
            }
            previous = Some(key.as_str());
        }
        validate_digest("workspace_digest", &self.workspace_digest)?;
        Ok(())
    }

    pub(crate) fn key(&self) -> Result<String, EffectReconciledError> {
        self.validate()?;
        let digest =
            canonical_identity_digest(EFFECT_RECONCILED_IDENTITY_DOMAIN, self).map_err(invalid)?;
        Ok(format!("effect-reconciled:{digest}"))
    }

    pub(crate) fn into_fact(self) -> Result<NewFact, EffectReconciledError> {
        let key = self.key()?;
        Ok(NewFact {
            kind: EFFECT_RECONCILED_FACT_KIND.into(),
            key,
            payload: serde_json::to_value(self).map_err(invalid)?,
        })
    }

    pub(crate) fn into_reconciled_obligations(self) -> Vec<String> {
        self.reconciled_obligations
    }

    pub(crate) fn validate_stored_fact(fact: &Fact) -> Result<Self, EffectReconciledError> {
        if fact.kind != EFFECT_RECONCILED_FACT_KIND {
            return Err(EffectReconciledError::Invalid(format!(
                "expected {EFFECT_RECONCILED_FACT_KIND}, got {}",
                fact.kind
            )));
        }
        let schema = fact
            .payload
            .get("schema")
            .and_then(serde_json::Value::as_str)
            .ok_or_else(|| EffectReconciledError::Invalid("missing schema field".into()))?;
        if schema != EFFECT_RECONCILED_SCHEMA {
            return Err(EffectReconciledError::SchemaUnsupported(schema.into()));
        }
        let value: Self = serde_json::from_value(fact.payload.clone()).map_err(invalid)?;
        value.validate()?;
        let expected_key = value.key()?;
        if fact.key != expected_key {
            return Err(EffectReconciledError::Invalid(
                "stored key does not match canonical reconciliation digest".into(),
            ));
        }
        Ok(value)
    }
}

/// Result of an explicit host/operator reconciliation of unresolved tool or
/// background effect obligations on a session.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EffectReconciliationReport {
    pub reconciled_obligations: Vec<String>,
    pub workspace_digest: Option<String>,
    pub already_clear: bool,
}

/// Append a host-authorized `effect.reconciled` fact covering all currently
/// unresolved obligations in `log` (if any), refusing fail-closed if log
/// integrity is invalid.
pub(crate) fn append_effect_reconciled(
    log: &aster_effect::FileLog,
    writer: &aster_effect::FileLogWriterFence,
    session_id: &str,
    workspace_digest: String,
    reconciled_at_ms: u64,
) -> anyhow::Result<EffectReconciliationReport> {
    use aster_effect::LogStore as _;

    let thread = super::thread_for_session(session_id);
    if !writer.is_for(log)? {
        anyhow::bail!("effect reconciliation requires the original log writer");
    }
    let facts = log.read(&thread)?;
    let probe = aster_effect::inspect_coding_phase(&facts)
        .map_err(|error| anyhow::anyhow!("fact_log_schema_error: {error}"))?;
    if probe.schema_error {
        anyhow::bail!(
            "fact_log_schema_error: fact log schema errors cannot be reconciled in-place; use /recover to review the workspace in a fresh session"
        );
    }
    let debt = super::receipts::fold_debt(&facts);
    if debt.integrity_invalid {
        anyhow::bail!(
            "fact_log_integrity_invalid: unresolved log integrity errors cannot be reconciled in-place; use /recover to review the workspace in a fresh session"
        );
    }
    let obligations: Vec<String> = debt.unresolved.into_iter().collect();
    if obligations.is_empty() {
        return Ok(EffectReconciliationReport {
            reconciled_obligations: Vec::new(),
            workspace_digest: None,
            already_clear: true,
        });
    }
    let record = EffectReconciledV1::new(
        session_id,
        &thread,
        obligations.clone(),
        workspace_digest.clone(),
        reconciled_at_ms,
    )?;
    let fact = record.into_fact()?;
    log.append(&thread, &[fact], None)?;
    Ok(EffectReconciliationReport {
        reconciled_obligations: obligations,
        workspace_digest: Some(workspace_digest),
        already_clear: false,
    })
}

fn validate_digest(field: &str, value: &str) -> Result<(), EffectReconciledError> {
    let hex = value.strip_prefix("sha256:").ok_or_else(|| {
        EffectReconciledError::Invalid(format!("{field} must use sha256:<64-hex> format"))
    })?;
    if hex.len() != 64
        || !hex
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
    {
        return Err(EffectReconciledError::Invalid(format!(
            "{field} must be a 64-character lowercase hex sha256 digest"
        )));
    }
    Ok(())
}

fn invalid(error: impl std::fmt::Display) -> EffectReconciledError {
    EffectReconciledError::Invalid(error.to_string())
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod formal_verification;
