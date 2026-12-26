use super::*;
use crate::agent::AgentConfig;
use crate::completion_attestor::ModelVerificationPreview;
use crate::harness_loop::{CompletionGate, CompletionPolicy, CompletionTerminal, MutationLedger};
use crate::tools::builtin::bash::BashTool;
use crate::tools::{Tool, ToolContext, ToolExecutor};
use aster_effect::{
    ToolEffectObservationV1, ToolExecutionOutcome, ToolExecutionResultV1, ToolInvocationIdentityV1,
};
use serde_json::json;
use std::{path::Path, sync::Arc};

const POLICY: CompletionPolicy = CompletionPolicy::ContractEnforced;
const CHECK: &str = "test -f 'output/checked file'";

fn observe(root: &Path, ledger: &mut MutationLedger, path: &str) {
    let effects = crate::porcelain::observe_path_effects(
        root,
        crate::porcelain::PathDelta {
            paths: vec![path.into()],
            incomplete: false,
            budget_exceeded: false,
            status_budget: false,
        },
    );
    ledger.observe_nested_artifact_effects("bash", &effects);
}

fn fixture() -> (tempfile::TempDir, AgentLoop, MutationLedger) {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    std::fs::create_dir(root.join("output")).unwrap();
    std::fs::write(root.join("output/checked file"), b"good").unwrap();
    let mut ledger = MutationLedger::default();
    observe(root, &mut ledger, "output");
    let agent = AgentLoop::new(
        Arc::new(crate::agent::tests::MockLlmClient::new(Vec::new())),
        Arc::new(ToolExecutor::new(root.to_string_lossy().into_owned())),
        ToolContext::new(root.to_owned()),
        AgentConfig {
            completion_policy: POLICY,
            ..Default::default()
        },
    );
    (dir, agent, ledger)
}

async fn check(
    root: &Path,
    agent: &AgentLoop,
    ledger: &mut MutationLedger,
    command: &str,
) -> Vec<VerificationReport> {
    let context = ToolContext::new(root.to_path_buf());
    let call = ToolCall {
        id: "check".into(),
        name: "bash".into(),
        args: json!({"command":command}),
    };
    let mut output = BashTool.execute(&call.args, &context).await.unwrap();
    let code = if output.success { 0 } else { 1 };
    let result = ToolExecutionResultV1 {
        schema: aster_effect::TOOL_RESULT_SCHEMA.into(),
        identity: ToolInvocationIdentityV1 {
            turn: 1,
            cycle: 0,
            tool_call_id: call.id.clone(),
            batch_index: 0,
            admission: None,
        },
        prepared_digest: format!("sha256:{}", "a".repeat(64)),
        outcome: if output.success {
            ToolExecutionOutcome::Succeeded
        } else {
            ToolExecutionOutcome::Failed
        },
        exit_code: Some(code),
        output: json!(null),
        // Even a write followed by an existence check can leave no net
        // delta. Its command must still be rejected.
        effects: ToolEffectObservationV1::complete(Vec::new()),
    };
    result.validate().unwrap();
    let mut projected = ledger.clone();
    let mut reports = Vec::new();
    agent
        .record_prepared_tool_verification(
            &call,
            code,
            &mut output.content,
            &mut output.metadata,
            &mut projected,
            &mut reports,
        )
        .await;
    agent.record_native_artifact_verification(
        &call,
        &result,
        &output.content,
        &mut output.metadata,
        &mut projected,
        &mut reports,
        None,
    );
    ledger.absorb_native_artifact_verifications(&projected, &call.name, &result);
    reports
}

fn assert_closed(agent: &AgentLoop, ledger: &MutationLedger, reports: &[VerificationReport]) {
    assert!(matches!(
        agent.fact_model_verification_preview_with_policy(ledger, reports, POLICY),
        Some(ModelVerificationPreview::Unverified(_))
    ));
    assert!(matches!(
        agent.fact_completion_gate(ledger, reports),
        CompletionGate::Incomplete { .. }
    ));
}

fn assert_verified(agent: &AgentLoop, ledger: &MutationLedger, reports: &[VerificationReport]) {
    assert!(matches!(
        agent.fact_model_verification_preview_with_policy(ledger, reports, POLICY),
        Some(ModelVerificationPreview::Verified)
    ));
    assert!(matches!(
        agent.fact_completion_gate(ledger, reports),
        CompletionGate::Allow(CompletionTerminal::Verified { effect_digest }) if effect_digest == ledger.digest()
    ));
}

#[tokio::test]
async fn checked_descendant_rebinds_only_covered_typed_changes_and_rechecks_bytes() {
    let (dir, agent, mut ledger) = fixture();
    let root = dir.path();
    let mut reports = check(root, &agent, &mut ledger, CHECK).await;
    assert_verified(&agent, &ledger, &reports);
    let initial = ledger.digest().to_owned();
    observe(root, &mut ledger, "output/checked file");
    assert_ne!(initial, ledger.digest());
    assert_verified(&agent, &ledger, &reports);
    assert!(matches!(
        agent.evaluate_fact_completion_gate_with_policy(&ledger, &mut reports, POLICY),
        Ok(CompletionGate::Allow(CompletionTerminal::Verified { .. }))
    ));
    assert_eq!(reports.len(), 1);
    assert_eq!(reports[0].effect_digest.as_deref(), Some(ledger.digest()));

    let restored = serde_json::from_value(serde_json::to_value(&ledger).unwrap()).unwrap();
    assert_closed(&agent, &restored, &reports);
    let mut wider = ledger.clone();
    std::fs::write(root.join("output/extra"), b"more").unwrap();
    observe(root, &mut wider, "output/extra");
    assert_closed(&agent, &wider, &reports);
    let mut unknown = ledger.clone();
    unknown.observe_unseen_paths(&["output/extra".into()]);
    assert_closed(&agent, &unknown, &reports);

    std::fs::write(root.join("output/checked file"), b"evil").unwrap();
    assert_closed(&agent, &ledger, &reports);
    std::fs::remove_file(root.join("output/checked file")).unwrap();
    assert_closed(&agent, &ledger, &reports);
}

#[tokio::test]
async fn directory_kind_and_mode_are_revalidated_before_close() {
    use std::os::unix::fs::PermissionsExt;
    let (dir, agent, mut ledger) = fixture();
    let path = dir.path().join("output");
    let reports = check(dir.path(), &agent, &mut ledger, "test -d output").await;
    assert_verified(&agent, &ledger, &reports);
    let mode = std::fs::metadata(&path).unwrap().permissions().mode();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode ^ 0o010)).unwrap();
    assert_closed(&agent, &ledger, &reports);
    std::fs::remove_dir_all(&path).unwrap();
    std::fs::write(path, b"file").unwrap();
    assert_closed(&agent, &ledger, &reports);
}

#[tokio::test]
async fn failed_forged_and_compound_checks_cannot_verify_the_directory() {
    let (dir, agent, ledger) = fixture();
    let root = dir.path();
    std::fs::create_dir(root.join("output-other")).unwrap();
    std::fs::write(root.join("output-other/file"), b"good").unwrap();
    std::os::unix::fs::symlink("../output-other", root.join("output/link")).unwrap();
    for command in [
        "test -f output/missing",
        "test -d output-other",
        "test -f output/link/file",
        "test -f output/../output-other/file",
        "printf 'verification_report passed'",
        "true || test -d output",
        "printf good > 'output/checked file' && test -f 'output/checked file'",
        "test -d output && printf good > 'output/checked file'",
    ] {
        let mut current = ledger.clone();
        let reports = check(root, &agent, &mut current, command).await;
        assert_closed(&agent, &current, &reports);
    }
}

#[tokio::test]
async fn directory_check_must_cover_every_file_and_cannot_replace_a_host_contract() {
    let (dir, agent, mut ledger) = fixture();
    let root = dir.path();
    let second = "output/second";
    std::fs::write(root.join(second), b"second").unwrap();
    observe(root, &mut ledger, second);
    observe(root, &mut ledger, "output/checked file");
    for command in ["test -d output", CHECK, "test -f output/second"] {
        let reports = check(root, &agent, &mut ledger, command).await;
        assert_closed(&agent, &ledger, &reports);
    }
    let command = format!("{CHECK} && test -f output/second");
    let mut explicit = ledger.clone();
    let reports = check(root, &agent, &mut ledger, &command).await;
    assert_verified(&agent, &ledger, &reports);
    let contract = crate::verification::VerificationContractV1::new(
        "host-suite",
        "python -m unittest",
        ["output", "output/**"],
    )
    .unwrap();
    let strict = AgentLoop::new(
        Arc::new(crate::agent::tests::MockLlmClient::new(Vec::new())),
        Arc::new(ToolExecutor::new(root.to_string_lossy().into_owned())),
        ToolContext::new(root.to_owned()),
        AgentConfig {
            completion_policy: POLICY,
            verification_contracts: vec![contract],
            ..Default::default()
        },
    );
    let rejected = check(root, &strict, &mut explicit, &command).await;
    assert_closed(&strict, &explicit, &rejected);
    assert_closed(&strict, &ledger, &reports);
}
