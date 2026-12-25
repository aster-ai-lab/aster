import std;
import json;
import aster_core;

fn test_interrupted_directory_scan_does_not_report_a_deletion() {
    var before = effects::Snapshot { .. };
    before.paths.append("report");
    before.items.push(effects::Stamp { path_len: 6, kind: 1, .. });
    var after = effects::Snapshot { .. };
    after.partial = true;
    var changed = false;
    let receipt = effects::delta(before, after, changed);
    assert(changed && find(receipt, "incomplete") >= 0);
    assert(find(receipt, "missing") < 0 && find(receipt, "report") < 0);
    let reversed = effects::delta(after, before, changed);
    assert(find(reversed, "report") < 0);
}

fn test_workspace_effect_state_order_and_mode() {
    var log = effects::Journal { .. };
    log.modified.append("ba");
    log.entries.push(effects::Change { offset: 0, length: 1, kind: 2, mode: 493, .. });
    var file = effects::Change { offset: 1, length: 1, kind: 1, mode: 420, .. };
    file.hash.append("sha256:");
    for _ in 64 { file.hash.push('e'); }
    log.entries.push(file);
    let expected = "bc7f3e862b81984dc65c1d0cdd682e5ce95d0cef6dce634dbcbb620617982759";
    assert(effects::effect_state(log)[..] == expected);
    log.entries[1].mode = 384;
    assert(effects::effect_state(log)[..] != expected);
    log.incomplete = true;
    assert(effects::effect_state(log).len == 0);
}

fn test_goal_progress_requires_mandatory_evidence() {
    for item, i in [
        """{"schema":"aster.verification_report.v1","status":"passed","checks":[{"id":"a","status":"passed","required":true}]}""",
        """{"schema":"aster.verification_report.v1","status":"passed","checks":[]}""",
        """{"schema":"aster.verification_report.v1","status":"passed","checks":[{"id":"a","status":"passed","required":false}]}""",
        """{"schema":"aster.verification_report.v1","status":"passed","checks":[{"id":"a","status":"skipped","required":true}]}""",
        """{"schema":"aster.verification_report.v1","status":"passed","checks":[{"id":"a","status":"passed","required":true}],"residual_risks":["unknown"]}""",
        """{"schema":"aster.verification_report.v1","status":"failed","checks":[{"id":"a","status":"passed","required":true}]}"""
    ] {
        var nodes: json::Node[>..] = [];
        var text: u8[>..] = [];
        let report, issue = json::parse(item, nodes, text);
        assert(issue.len == 0 && goal_proof::report(report) == (i == 0));
    }
}

fn test_accepted_steps_preserve_plan_identity() {
    let proposal = """
{"goal":"Check the label","complexity":"Simple","estimated_steps":2,"required_tools":["read","ls"],"steps":[
{"id":"find","content":"Locate the note","priority":"high","status":"pending","tool":"ls","success_criteria":"The path is known."},
{"id":"check","content":"Check the label","priority":"medium","status":"pending","dependencies":["find"],"success_criteria":"It is blue."}]}
""";
    var nodes: json::Node[>..] = [];
    var text: u8[>..] = [];
    let plan, err = json::parse(proposal, nodes, text);
    assert(err.len == 0);
    var before = plan::Definition { .. };
    var invalid = plan::Definition { .. };
    var after = plan::Definition { .. };
    assert(plan::build(plan, "", false, before));
    assert(before.ready[..] == "find");
    assert(!plan::build(plan, "", false, invalid, true, "check"));
    assert(plan::build(plan, "", false, after, true, "find"));
    assert(before.identity[..] == after.identity[..] && after.finished == 1 && after.ready[..] == "check");
    var saved: json::Node[>..] = [];
    var buf: u8[>..] = [];
    let row, issue = json::parse(after.wire, saved, buf);
    assert(issue.len == 0);
    var fabricated = plan::Definition { .. };
    assert(!plan::build(row, "", false, fabricated));
    var complete = plan::Definition { .. };
    assert(plan::build(row, "", false, complete, true, "check"));
    assert(complete.identity[..] == before.identity[..] && complete.ready.len == 0 && complete.finished == 2);
}

fn test_automatic_slice_boundaries() {
    assert(policy::advance_goal(2, 999, false, 86399999));
    assert(!policy::advance_goal(3, 1, false, 10));
    assert(!policy::advance_goal(0, 1000, false, 10));
    assert(!policy::advance_goal(0, 10, false, 86400000));
    assert(!policy::advance_goal(0, 10, true, 10));
}
