// Native SDK invocations own the same session lease, gates, task broker and
// large-output store as a model turn. They do not invent assistant messages.
namespace agent;
import std;
import aster_core;
import sync;
import channel;

fn direct_call(run: Run&, call: const model::Call&, raw: const u8[:], totals: Usage&,
               result: u8[>..]&, declined: bool&, exit_status: i64&, details: u8[>..]&, emit_close: bool = true) -> bool {
    var log = effects::Journal { .. };
    let problem = effects::open(log, run.directory, run.session);
    defer effects::close(log);
    if problem.len > 0 { result.append(problem); return false; }
    effects::allow_readers(log);
    run.unreconciled = effects::unresolved(log)[..] != "[]";
    run.outputs = channel::open_bytes(1, store::MAX_HISTORY);
    run.output_lock = sync::mutex_new();
    defer { channel::release(run.outputs); sync::mutex_free(run.output_lock); }
    var history: u8[>..] = [];
    var prior_model: u8[>..] = [];
    var prior: u8[>..] = [];
    if run.outputs.id == 0 || run.output_lock.h == 0 ||
       !store::load(run.root, run.directory, run.workspace, run.session, history, prior_model, run.sessions_dir) ||
       !snapshot::verify(run.sessions_dir, run.workspace, run.directory, run.session, run.outputs, run.package_context.binding) ||
       !artifacts::snapshot_array(run, prior) {
        result.append("Unable to load a valid session snapshot.");
        return false;
    }
    if sync::cancel_token_is_canceled(run.cancel) { return false; }
    var available: u8[>..] = [];
    skills::catalog(run, available);
    run.skills.append(available[..]);
    var progress = convergence::Progress { .. };
    var timeout_meta: u8[>..] = [];
    var active: jobs::Job[>..] = [];
    var trees: gitops::Tree[>..] = [];
    defer gitops::finish(run.workspace, trees);
    var refused = 0;
    var diff: u8[>..] = [];
    var photos = images::Batch { .. };
    var committed: u8[>..] = [];
    var screen = desktop::State { .. };
    var context: u8[>..] = [];
    var digest: u8[>..] = [];
    var scope: u8[>..] = [];
    if may_fork(call.name) {
        let win = if run.model.context > 0 { run.model.context } else { 128000 };
        if !scopetree::compile_context(log, history, win, context, digest, scope) {
            result.append("Unable to compile the parent task context.");
            return false;
        }
    }
    let source = TaskPrefix { messages: context[..], digest: digest[..], scope: scope[..] };
    tool_open(run, call, raw);
    let success = invoke_one(run, call, raw, totals, result, timeout_meta, declined, progress, refused, active,
        trees, log, exit_status, diff, photos, committed, screen, details, source);
    var outputs: u8[>..] = [];
    let captured = jobs::finish(active, log, result) && artifacts::snapshot_array(run, outputs);
    let changed = prior[..] != outputs[..];
    let saved = captured && ((totals.calls == 0 && !changed) ||
        snapshot::auxiliary(run.sessions_dir, run.workspace, run.directory, run.session, totals,
            if changed { outputs[..] } else { "" }));
    if !saved {
        totals.incomplete = true;
        result.append("\nThe tool may have run, but its output or usage could not be saved.");
    }
    declined = declined || refused > 0;
    if emit_close { tool_close(run, call, raw, success && saved, exit_status, result, diff, timeout_meta); }
    return success && saved;
}

thread_fn direct_worker(run: Run, call: model::Call, raw: u8[]) {
    var current = run;
    var totals = Usage { .. };
    var result: u8[>..] = [];
    var details: u8[>..] = [];
    var declined = false;
    var status = -1;
    let ok = admitted(current) && direct_call(current, call, raw, totals, result, declined, status, details);
    let state = if sync::cancel_token_is_canceled(run.cancel) { "cancelled" }
        else if ok { "completed" } else if declined { "denied" } else { "failed" };
    let meta = str("{\"exitCode\":", status, ",\"ok\":", ok, ",\"callId\":\"", call.id[..], "\"}");
    post(Event { kind: HOST_TOOL_RESULT, owner: run.owner, key: state, data: result[..],
        usage: totals, metadata: meta[..], .. });
}
