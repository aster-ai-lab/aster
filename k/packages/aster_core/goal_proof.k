// Facts from an older process must carry a successful host verification
// bound to this Run. A narrative answer or plan update is insufficient.
namespace goal_proof;
import std;
import json;
import .value;

struct Evidence {
    valid: bool = true,
    receipts: i64 = 0,
    capability: u8[..128] = "",
    checked: bool = false,
    digest: u8[..128] = "",
    effect: u8[..128] = "",
    source: u8[..128] = "",
}

fn report(data: json::Node?) -> bool {
    let checks = json::member(data, "checks");
    guard checks else { return false; }
    let risks = json::member(data, "residual_risks");
    if value::text(data, "schema") != "aster.verification_report.v1" || value::text(data, "status") != "passed" ||
        (risks && (!value::is_array(risks) || risks.first != null)) || !value::is_array(checks) { return false; }
    var required = false;
    json::each(checks) { check =>
        let status = value::text(check, "status");
        if status == "failed" || status == "needs_review" || value::text(check, "residual_risk").len != 0 { return false; }
        if value::flag(check, "required") {
            if status != "passed" || value::text(check, "id").len == 0 { return false; }
            required = true;
        }
    }
    return required;
}

fn observe(e: Evidence&, data: json::Node?, sid: const u8[:], run: const u8[:]) {
    let receipt = json::member(data, "receipt");
    if !receipt { return; }
    let identity = json::member(receipt, "identity");
    let admission = json::member(identity, "admission");
    let digest = value::text(admission, "capability_binding_digest");
    let effects = json::member(receipt, "effects");
    let changes = json::member(effects, "changes");
    let external = json::member(effects, "unresolved_external_operations");
    if value::text(admission, "thread_id") != sid || value::text(admission, "run_id") != run || digest.len == 0 ||
        digest.len > e.capability.cap || (e.capability.len > 0 && digest != e.capability[..]) ||
        value::text(effects, "completeness") != "complete" || (external && external.first != null) {
        e.valid = false;
        return;
    }
    if e.capability.len == 0 { e.capability.append(digest); }
    e.receipts++;
    if changes && changes.first != null { e.checked = false; }
    if value::text(receipt, "outcome") != "succeeded" { return; }
    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let output, err = json::parse(value::text(receipt, "output"), nodes, decoded);
    if err.len > 0 || value::text(output, "kind") != "aster.fact_tool_result" || value::flag(output, "is_error") {
        e.valid = false;
        return;
    }
    let meta = json::member(output, "metadata");
    let author = value::text(meta, "verification_author");
    let item = json::member(meta, "verification_report");
    if !item { return; }
    let binding = value::text(item, "effect_digest");
    e.checked = (author == "" || author == "host" || author == "verifier") && binding.len <= e.digest.cap && report(item);
    if e.checked {
        e.digest.clear();
        e.digest.append(binding);
    }
}

fn boundary(e: Evidence&, data: json::Node?, seq: i64) {
    let cut = json::member(data, "log_cut");
    let source = value::text(cut, "digest");
    let digest = value::text(data, "effect_digest");
    if source.len != 64 || digest.len > e.effect.cap || value::number(cut, "seq") != seq - 1 ||
        value::text(data, "forced_stop").len > 0 || value::text(data, "terminal") == "unverified" {
        e.valid = false;
        return;
    }
    e.source.clear();
    e.source.append(source);
    e.effect.clear();
    e.effect.append(digest);
}

fn bound(e: const Evidence&, body: json::Node?) -> bool {
    if !e.valid || e.receipts == 0 || e.source.len != 64 || value::text(body, "source_digest") != e.source[..] { return false; }
    let external = json::member(body, "attestation");
    if external { return e.effect.len == 64 && value::text(external, "effect_digest") == e.effect[..] && report(external); }
    return e.checked && e.digest[..] == e.effect[..];
}
