//! Live evidence for a Bash check when a non-Git watch only retained a
//! directory after-image. A directory's own identity does not commit to
//! descendant bytes, so keep the checked identities until the gate runs.

use super::{VerificationCheck, VerificationReport, VerificationStatus};
use crate::harness_loop::MutationLedger;
use aster_effect::{ToolFileIdentityV1, ToolFileKind, ToolObservationCompleteness};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Component, Path};

pub(crate) const SUBJECT: &str = "shell:directory_state";

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DirectoryCheck {
    checked: BTreeSet<String>,
    observed: BTreeMap<String, ToolFileIdentityV1>,
}

pub(crate) fn has_directory(ledger: &MutationLedger) -> bool {
    ledger.observed_records().iter().any(|record| {
        record
            .after_identity
            .as_ref()
            .is_some_and(|after| after.kind == ToolFileKind::Directory)
    })
}

// Accept only literal predicates joined by success. The general shell
// segment matcher also finds skipped predicates and write-then-check tails.
fn predicate(root: &Path, segment: &str) -> Option<(String, ToolFileKind)> {
    let segment = segment.trim();
    let (token, kind) = if let Some(token) = segment.strip_prefix("test -f ") {
        (token, ToolFileKind::File)
    } else {
        (segment.strip_prefix("test -d ")?, ToolFileKind::Directory)
    };
    let token = token.trim();
    let (literal, quoted) = match token.chars().next()? {
        quote @ ('\'' | '"') => (token.strip_prefix(quote)?.strip_suffix(quote)?, true),
        _ => (token, false),
    };
    if literal.is_empty()
        || !literal
            .chars()
            .all(|ch| ch.is_alphanumeric() || "/._-".contains(ch) || (quoted && ch == ' '))
    {
        return None;
    }
    let path = Path::new(literal);
    let relative = if path.is_absolute() {
        path.strip_prefix(root).ok()?
    } else {
        path
    };
    // Porcelain records workspace-relative paths with '/' on every OS.
    let mut normalized = Vec::new();
    for component in relative.components() {
        match component {
            Component::Normal(part) => normalized.push(part.to_str()?),
            Component::CurDir => {}
            _ => return None,
        }
    }
    (!normalized.is_empty()).then(|| (normalized.join("/"), kind))
}

fn read_identities(
    root: &Path,
    paths: Vec<String>,
) -> Option<BTreeMap<String, ToolFileIdentityV1>> {
    let observed = crate::porcelain::observe_path_effects(
        root,
        crate::porcelain::PathDelta {
            paths,
            incomplete: false,
            budget_exceeded: false,
            status_budget: false,
        },
    );
    if observed.completeness != ToolObservationCompleteness::Complete {
        return None;
    }
    Some(
        observed
            .changes
            .into_iter()
            .map(|change| (change.path, change.after))
            .collect(),
    )
}

impl DirectoryCheck {
    pub(crate) fn capture(root: &Path, command: &str, ledger: &MutationLedger) -> Option<Self> {
        if !has_directory(ledger)
            || ledger.has_failed_effects()
            || ledger.has_open_children()
            || ledger.has_unresolved_effects()
            || ledger.observation_incomplete()
            || command.len() > aster_effect::MAX_TOOL_EFFECT_CANONICAL_BYTES
            || command.contains(['\n', '\r'])
        {
            return None;
        }
        let mut predicates = BTreeMap::new();
        for segment in command.split("&&") {
            let (path, kind) = predicate(root, segment)?;
            if predicates.insert(path, kind).is_some()
                || predicates.len() > aster_effect::MAX_TOOL_EFFECT_PATHS
            {
                return None;
            }
        }
        let paths = ledger
            .paths()
            .map(str::to_owned)
            .chain(predicates.keys().cloned())
            .collect();
        let observed = read_identities(root, paths)?;
        let mut checked = BTreeSet::new();
        for (path, kind) in predicates {
            let identity = observed.get(&path)?;
            if identity.kind != kind
                || (kind == ToolFileKind::File && identity.content_digest.is_none())
            {
                return None;
            }
            checked.insert(path);
        }
        let proof = Self { checked, observed };
        proof.covers(ledger).then_some(proof)
    }

    // A replay can add the checked file to a directory-only ledger. Never
    // extend a check to a sibling, a path suffix, or an untyped after-state.
    fn covers(&self, ledger: &MutationLedger) -> bool {
        !ledger.is_empty()
            && ledger.observed_records().iter().all(|record| {
                let Some(after) = &record.after_identity else {
                    return false;
                };
                self.observed.get(&record.path) == Some(after)
                    && match after.kind {
                        ToolFileKind::Directory => self
                            .checked
                            .iter()
                            .any(|path| Path::new(path).starts_with(&record.path)),
                        ToolFileKind::File => self.checked.contains(&record.path),
                        _ => false,
                    }
            })
    }

    pub(crate) fn report(
        &self,
        root: &Path,
        ledger: &MutationLedger,
    ) -> Option<VerificationReport> {
        if ledger.has_failed_effects()
            || ledger.has_open_children()
            || ledger.has_unresolved_effects()
            || ledger.observation_incomplete()
            || !self.covers(ledger)
            || read_identities(root, self.observed.keys().cloned().collect())? != self.observed
        {
            return None;
        }
        let checks = self
            .checked
            .iter()
            .map(|path| {
                VerificationCheck::required(
                    format!("checked:{path}"),
                    "directory_state",
                    format!("Host re-observed the checked workspace path {path}"),
                )
                .with_status(VerificationStatus::Passed)
            })
            .collect();
        Some(VerificationReport::new(SUBJECT, checks).with_effect_digest(ledger.digest()))
    }
}
