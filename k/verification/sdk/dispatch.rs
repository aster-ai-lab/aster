use super::TestResult;
use aster_core::queue::{ExternalTaskResult, LaneHandlerConfig, SessionLane, TaskHandlerMode};
use aster_core::{AgentSession, SubagentStatus, WorkerAgentSpec};
use serde_json::json;
use std::fs;
use std::path::Path;

pub fn writer(case: &str) -> Option<&'static str> {
    match case {
        "worker_write" => Some("write"),
        "worker_edit" => Some("edit"),
        "worker_patch" => Some("patch"),
        _ => None,
    }
}

#[derive(Default)]
pub struct Dispatch {
    pub delegated: bool,
    pub child_count: usize,
    pub child_call_ok: bool,
    pub child_finished: bool,
    pub child_output: bool,
    pub child_success: bool,
    pub ready: bool,
    pub routed: bool,
    pub hybrid: bool,
    pub healthy: bool,
    pub pool_present: bool,
    pub provider_calls: u64,
    pub recorded: u64,
}

impl Dispatch {
    pub async fn start(
        &mut self,
        session: &AgentSession,
        root: &Path,
        case: &str,
    ) -> TestResult<()> {
        match case {
            "worker" | "worker_fanout" | "worker_json" | "worker_write" | "worker_edit"
            | "worker_patch" => {
                let code = fs::read_to_string(root.join("fixture.txt"))?;
                let mutation = writer(case);
                let name = if mutation.is_some() {
                    "parcel-writer"
                } else {
                    "parcel-reader"
                };
                let spec = if let Some(tool) = mutation {
                    WorkerAgentSpec::implementer(name, "write the parcel marker").with_permissions(
                        aster_core::permissions::PermissionPolicy::new()
                            .allow(&format!("{tool}(data/result.txt)"))
                            .deny("bash"),
                    )
                } else {
                    WorkerAgentSpec::read_only(name, "read the parcel marker")
                }
                .with_prompt(fs::read_to_string(root.join("role.txt"))?)
                .with_max_steps(3);
                session.register_worker_agent(WorkerAgentSpec::read_only(name, "prior"))?;
                let profile = session.register_worker_agent(spec)?;
                if case == "worker_fanout" {
                    session.register_worker_agent(
                        WorkerAgentSpec::read_only("harbor-reader", "read the harbor marker")
                            .with_prompt(fs::read_to_string(root.join("harbor.txt"))?)
                            .with_max_steps(3),
                    )?;
                }
                let tasks: serde_json::Value =
                    serde_json::from_str(&fs::read_to_string(root.join("tasks.json"))?)?;
                let count = tasks.as_array().map_or(0, Vec::len);
                let result = if mutation.is_some() {
                    let (mut events, thread) = session
                        .tool_with_events("task", json!({"tasks": tasks, "timeout_ms": 45000}));
                    while let Some(event) = events.recv().await {
                        if let aster_core::AgentEvent::ConfirmationRequired { tool_id, .. } = event
                        {
                            session.confirm_tool_use(&tool_id, false, None).await?;
                        }
                    }
                    thread.await??
                } else {
                    session.tool("task", json!({"tasks": tasks})).await?
                };
                let children = session.subagent_tasks().await;
                self.child_count = children.len();
                self.child_call_ok = result.exit_code == 0;
                self.child_output = result.output.contains(&code);
                self.child_finished = !children.is_empty()
                    && children
                        .iter()
                        .all(|c| c.status == SubagentStatus::Completed);
                self.child_success =
                    !children.is_empty() && children.iter().all(|c| c.success == Some(true));
                self.delegated = profile.name == name
                    && self.child_call_ok
                    && count > 0
                    && children.len() == count
                    && self.child_output
                    && (case != "worker_fanout" || result.output.contains("Harbor85"))
                    && self.child_finished
                    && self.child_success
                    && children
                        .iter()
                        .all(|c| c.agent == name || c.agent == "harbor-reader")
                    && children.iter().filter(|c| c.agent == name).count() == 1
                    && session.pending_subagent_tasks().await.is_empty();
                let target = root.join("workspace/data/result.txt");
                if mutation.is_some() {
                    self.delegated &=
                        fs::read_to_string(target).ok() == Some(format!("code={code}\n"));
                } else {
                    fs::write(target, result.output)?;
                }
            }
            "external" | "hybrid" => {
                let stats = session.task_scheduler_stats().await?;
                let health = session.task_scheduler_health().await?;
                let pool = session.model_generation_pool_health().await?;
                self.pool_present = pool.is_some();
                let mode = if case == "external" {
                    TaskHandlerMode::External
                } else {
                    TaskHandlerMode::Hybrid
                };
                session
                    .set_lane_handler(
                        SessionLane::Query,
                        LaneHandlerConfig {
                            mode,
                            timeout_ms: 5000,
                        },
                    )
                    .await?;
                let queue = session.queue_stats().await;
                self.ready = queue.total_active == 0
                    && queue.total_pending == 0
                    && stats.active == health.active
                    && pool == session.model_generation_pool_health().await?
                    && pool.is_none_or(|p| {
                        p.local_max_concurrency == p.local_reserved + p.local_available
                    })
                    && queue
                        .lanes
                        .get("Query")
                        .is_some_and(|lane| lane.handler_mode == mode);
            }
            _ => {}
        }
        Ok(())
    }

    pub async fn poll(&mut self, session: &AgentSession, root: &Path) -> TestResult<()> {
        if self.routed {
            return Ok(());
        }
        let tasks = session.pending_external_tasks().await;
        let [task] = tasks.as_slice() else {
            return Ok(());
        };
        if task.session_id != session.session_id()
            || task.lane != SessionLane::Query
            || task.command_type != "read"
            || task.payload["file_path"] != "data/info.txt"
        {
            return Ok(());
        }
        let code = fs::read_to_string(root.join("fixture.txt"))?;
        let receipt = || ExternalTaskResult {
            success: true,
            result: json!({"output": format!("code={code}\n"), "exit_code": 0}),
            error: None,
        };
        let waiting = session.queue_stats().await;
        self.routed = waiting.external_pending == 1
            && session
                .complete_external_task(&task.task_id, receipt())
                .await
            && !session
                .complete_external_task(&task.task_id, receipt())
                .await;
        Ok(())
    }

    pub async fn finish(&mut self, session: &AgentSession, case: &str) -> TestResult<()> {
        if matches!(case, "external" | "hybrid") {
            let until = std::time::Instant::now() + std::time::Duration::from_secs(10);
            let metrics = loop {
                let metrics = session.model_middleware_health();
                if (metrics.provider_calls >= 3 && metrics.provider_calls == metrics.usage_recorded)
                    || std::time::Instant::now() >= until
                {
                    break metrics;
                }
                tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            };
            self.provider_calls = metrics.provider_calls;
            self.recorded = metrics.usage_recorded;
            session
                .set_lane_handler(SessionLane::Query, LaneHandlerConfig::default())
                .await?;
            let idle = session.queue_stats().await;
            self.healthy = idle.external_pending == 0
                && idle.total_pending == 0
                && idle.total_active == 0
                && idle
                    .lanes
                    .get("Query")
                    .is_some_and(|lane| lane.handler_mode == TaskHandlerMode::Internal);
        }
        Ok(())
    }
}

pub fn artifact(session: &AgentSession, root: &Path, uri: &str) -> bool {
    session.get_artifact(uri).is_some_and(|item| {
        item.artifact_uri == uri
            && item.tool_name == "bash"
            && item.original_bytes == item.content.len()
            && fs::read_to_string(root.join("workspace/data/source.txt"))
                .as_ref()
                .ok()
                == Some(&item.content)
    })
}

pub async fn workspace_probe(
    session: &AgentSession,
    root: &Path,
    case: &str,
    uri: &mut String,
) -> TestResult<u8> {
    if !matches!(
        case,
        "program" | "batch" | "artifact" | "agent_release" | "web_budget"
    ) {
        return Ok(0);
    }
    let code = fs::read_to_string(root.join("fixture.txt"))?;
    let params: serde_json::Value = serde_json::from_slice(&fs::read(root.join("args.json"))?)?;
    if case == "agent_release" || case == "web_budget" {
        let prefix = if case == "web_budget" {
            for (key, bound) in [("low", "512"), ("high", "32768")] {
                let record = session.tool("web_search", params[key].clone()).await?;
                if record.exit_code == 0
                    || !record.output.contains("full_text_bytes")
                    || !record.output.contains(bound)
                {
                    return Ok(if key == "low" { 3 } else { 4 });
                }
            }
            "rejected=7,32769 field=full_text_bytes lower_limit=512 upper_limit=32768"
        } else {
            use aster_core::release::{
                agent_harness_compatibility_v1, AgentReleaseManifest, AgentReleaseProvenance,
            };
            let manifest =
                AgentReleaseManifest::parse(&fs::read_to_string(root.join("asset.acl"))?)?;
            let capabilities = agent_harness_compatibility_v1();
            manifest.verify_compatibility(&capabilities)?;
            let field = |k: &str| params[k].as_str().unwrap_or_default();
            let refs = [
                AgentReleaseProvenance::new("builder", field("uri"), field("builder"))?,
                AgentReleaseProvenance::new(
                    "source",
                    "https://example.test/code",
                    field("source"),
                )?,
            ];
            if manifest
                .bind_publication(field("artifact"), refs[..1].iter().cloned())
                .is_ok()
            {
                return Ok(4);
            }
            let final_doc = manifest.bind_publication(field("artifact"), refs)?;
            final_doc.verify_compatibility(&capabilities)?;
            if final_doc.identity() == manifest.identity()
                || final_doc.artifact().digest() != field("artifact")
                || !final_doc
                    .canonical_acl()
                    .contains(&format!("urn:aster:builder:{code}"))
            {
                return Ok(5);
            }
            "published_image_changed=true exact_provenance_bound=true verified=true"
        };
        let result = session
            .write_file("data/result.txt", &format!("{prefix}\ncode={code}\n"))
            .await?;
        return Ok(if result.exit_code == 0 { 7 } else { 6 });
    }
    let output = if case == "artifact" {
        session.bash("cat data/source.txt").await?
    } else {
        let result = session.tool(case, params).await?;
        if result.exit_code != 0 {
            return Ok(2);
        }
        result.output
    };
    if case == "artifact" {
        const PREFIX: &str = "aster://tool-output/bash/";
        let Some((_, rest)) = output.split_once(PREFIX) else {
            return Ok(3);
        };
        let Some(digest) = rest.get(..64) else {
            return Ok(3);
        };
        if output.contains(&code) {
            return Ok(3);
        }
        uri.push_str(PREFIX);
        uri.push_str(digest);
        if !artifact(session, root, uri) {
            return Ok(4);
        }
    } else if !output.contains(&code) || (case == "batch" && !output.contains("Harbor85")) {
        return Ok(5);
    }
    let result = session
        .write_file("data/result.txt", &format!("code={code}\n"))
        .await?;
    Ok(if result.exit_code == 0 { 7 } else { 6 })
}

struct Handbook(aster_core::package_context::PackageContextDocumentV1);

#[async_trait::async_trait]
impl aster_core::package_context::PackageContextProvider for Handbook {
    fn name(&self) -> &str {
        "test-handbook"
    }

    async fn query(
        &self,
        request: &aster_core::package_context::PackageContextRequestV1,
    ) -> aster_core::package_context::PackageContextResult<
        aster_core::package_context::PackageContextResponseV1,
    > {
        request.validate()?;
        aster_core::package_context::PackageContextResponseV1::new(
            request,
            vec![self.0.clone()],
            false,
        )
    }
}

pub fn handbook(root: &Path) -> TestResult<aster_core::package_context::PackageContextSession> {
    use aster_core::package_context::{
        PackageBindingV1, PackageContextRequestV1, PackageContextSession,
    };
    let binding: PackageBindingV1 = serde_json::from_slice(&fs::read(root.join("binding.json"))?)?;
    let reference = PackageContextRequestV1::new(
        "package-session",
        "What is the retry policy?",
        binding.clone(),
    )?;
    if reference.request_digest
        != "sha256:79184c463154d17057447ec2ad03c0f8c352d5f921a6b71d3dabdd6003467b8f"
    {
        return Err(std::io::Error::from(std::io::ErrorKind::InvalidData).into());
    }
    let provider = Handbook(serde_json::from_slice(&fs::read(
        root.join("document.json"),
    )?)?);
    Ok(PackageContextSession::new(
        binding,
        std::sync::Arc::new(provider),
    )?)
}

pub const CONVERT: &str = "use_tool_research_convert_0123456789abcdef";

struct Converter {
    result: aster_core::UseRuntimeTaskExecutionV1,
    called: std::sync::Arc<std::sync::atomic::AtomicUsize>,
}

#[async_trait::async_trait]
impl aster_core::UseRuntimeTaskDispatcher for Converter {
    async fn invoke(
        &self,
        request: aster_core::UseRuntimeTaskRequestV1,
    ) -> aster_core::UseRuntimeTaskResult<aster_core::UseRuntimeTaskExecutionV1> {
        request.validate()?;
        self.called
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        if request.projection.tool_name != CONVERT || request.argv != ["--input", "parcel.txt"] {
            return Err(aster_core::UseRuntimeTaskError::Dispatch(
                "unexpected arguments".into(),
            ));
        }
        self.result.validate_for(&request.projection)?;
        Ok(self.result.clone())
    }
}

pub async fn runtime_task(
    session: &AgentSession,
    root: &Path,
    called: std::sync::Arc<std::sync::atomic::AtomicUsize>,
) -> TestResult<bool> {
    use aster_core::capability::{
        CapabilityContribution, CapabilityDescriptor, CapabilityKind, CapabilitySet,
        CapabilitySource, CodeCatalogGeneration, SessionCapabilityBatch, Sha256Digest,
    };
    let spec: aster_core::UseRuntimeTaskProjectionV1 =
        serde_json::from_slice(&fs::read(root.join("projection.json"))?)?;
    let result = serde_json::from_slice(&fs::read(root.join("execution.json"))?)?;
    let digest = fs::read_to_string(root.join("catalog.txt"))?;
    let source = CapabilitySource::host(
        "test-runtime",
        Sha256Digest::new(spec.lifecycle_identity.package_digest.clone())?,
    )?;
    let descriptor = CapabilityDescriptor::new(
        &source,
        CapabilityKind::Tool,
        "convert",
        CONVERT,
        Sha256Digest::new(digest.clone())?,
        [],
    )?;
    let id = descriptor.id().clone();
    let set = CapabilitySet::from_contributions(
        CodeCatalogGeneration::new(1),
        [CapabilityContribution::new(source, [descriptor])?],
    )?;
    let mut batch = SessionCapabilityBatch::new(set)?;
    let adapter = aster_core::UseRuntimeTaskProjectionAdapter::new(
        digest,
        spec,
        std::sync::Arc::new(Converter { result, called }),
    )?;
    batch.stage(id, adapter)?;
    session
        .apply_capability_batch(batch, Default::default())
        .await?;
    Ok(session
        .projected_capability_names()
        .iter()
        .any(|name| name == CONVERT))
}
