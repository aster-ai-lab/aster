import std;
import os;
import sync;
import aster_core;
import aster_sdk;
import .sdk_fixture;

fn test_sdk_waiting_turn_priorities_cancel_and_capacity() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let current = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let low = sdk::session(app);
    let first = sdk::session(app);
    let second = sdk::session(app);
    let cancelled = sdk::session(app);
    assert(sdk::set_concurrency(app, 1, 2));
    assert(sdk::set_task_priority(app, low, 4));
    assert(sdk::set_task_priority(app, first, 0) && sdk::set_task_priority(app, second, 0));
    assert(!sdk::set_task_priority(app, cancelled, 5));
    let write = """{"file_path":"held","content":"start"}""";
    assert(sdk::governed_tool(app, current, "write", write));
    assert(!sdk::set_concurrency(app, 2, 2));
    assert(sdk::tool_with_events(app, low, "write", """{"file_path":"low","content":"last"}"""));
    assert(sdk::tool_with_events(app, first, "write", """{"file_path":"first","content":"first"}"""));
    assert(sdk::tool_with_events(app, second, "write", """{"file_path":"second","content":"second"}"""));
    assert(sdk::send(app, cancelled, "do not send"));
    let stats, valid = sdk::task_scheduler_stats(app, low);
    assert(valid && stats.active == 1 && stats.pending == 4 && stats.admitted == 1);
    assert(stats.pending_by_priority[0] == 2 && stats.pending_by_priority[4] == 1);
    let queue, present = sdk::queue_stats(app, cancelled);
    assert(present && queue.lanes[lanes::GENERATE].pending == 1);
    assert(sdk::cancel(app, cancelled));
    var approvals = 0;
    var aborted = 0;
    var order: u8[>..] = [];
    while app.active > 0 {
        let event, ok = sdk::stream(app);
        if !ok { continue; }
        if event.kind == agent::REQUEST {
            assert(event.owner == current && stat_kind(config::join_path(dir, "low"), false) == 0);
            assert(sdk::confirm_tool_use(app, current, event.key, true));
            approvals++;
        }
        if event.kind == agent::FINISHED {
            assert(event.owner == cancelled && event.key == "cancelled" && event.usage.calls == 0);
            aborted++;
        }
        if event.kind == agent::HOST_TOOL_RESULT {
            assert(event.key == "completed");
            format(order, event.owner);
        }
    }
    assert(approvals == 1 && aborted == 1);
    assert(order[..] == str(current, first, second, low)[..]);
    let health, alive = sdk::task_scheduler_health(app, current);
    assert(alive && health.admitted == 4 && health.released == 4 && health.peak_active == 1);
    assert(health.cancelled == 1 && health.active == 0 && health.pending == 0);
    let pool, available = sdk::model_generation_pool_health(app, low);
    assert(available && pool.local_reserved == 0 && pool.local_available == 2 && pool.local_pending == 0);
    let metrics, seen = sdk::model_middleware_health(app, cancelled);
    assert(seen && metrics.provider_calls == 0);
    sdk::close(app);
}

fn test_sdk_waiting_cancel_before_write_and_close() {
    var app = sdk::Agent { .. };
    var dir: u8[>..] = [];
    let active = local_sdk(app, dir);
    defer os::remove_dir_all(dir);
    let waiting = sdk::session(app);
    assert(sdk::set_concurrency(app, 1, 1));
    let args = """{"file_path":"cancelled","content":"bad"}""";
    assert(sdk::governed_tool(app, active, "write", args));
    assert(sdk::tool_with_events(app, waiting, "write", args));
    assert(sdk::cancel(app, waiting));
    sdk::close(app);
    assert(app.scheduler.pending == 0 && app.scheduler.active == 0 && app.scheduler.closed);
    assert(app.waiting.len == 0 && app.pool.reserved.h == 0);
    assert(stat_kind(config::join_path(dir, "cancelled"), false) == 0);
}

fn test_sdk_aging_and_generation_capacity() {
    var quota = modelpool::Pool { max_concurrency: 1, .. };
    assert(modelpool::init(quota));
    var token = sync::cancel_token_new();
    assert(modelpool::reserve(quota, token));
    assert(sync::atomic_i64_load(quota.reserved) == 1);
    sync::cancel_token_cancel(token);
    assert(!modelpool::reserve(quota, token));
    assert(sync::atomic_i64_load(quota.reserved) == 1 && sync::atomic_i64_load(quota.waiting) == 0);
    modelpool::release(quota);
    modelpool::close(quota);
    sync::cancel_token_release(token);
    for i in 5 {
        assert(policy::task_rank(i, 0) == i);
        assert(policy::task_rank(i, 4) == 0);
    }
}

fn test_host_usage_cache_presence_and_metered_failures() {
    var stats = workqueue::Middleware { .. };
    var reply = model::Completion { has_usage: true, input: 20, output: 3,
        has_cache: true, cached: 8, has_write: true, cache_written: 4, .. };
    workqueue::record(stats, model::host_usage(reply, true), true);
    assert(stats.cached_tokens == 8 && stats.cache_write_tokens == 4);
    assert(stats.cache_read_reports == 1 && stats.cache_write_reports == 1);
    reply.cached = 0;
    reply.cache_written = 0;
    reply.has_write = false;
    workqueue::record(stats, model::host_usage(reply, false), false);
    assert(stats.cache_read_reports == 2 && stats.cache_write_reports == 1);
    reply.has_usage = false;
    reply.text.append("unmetered");
    workqueue::record(stats, model::host_usage(reply, true), true);
    assert(stats.input_tokens == 40 && stats.output_tokens == 6);
    assert(stats.provider_calls == 3 && stats.usage_recorded == 2 && stats.failed_calls == 1);
    assert(stats.streaming_calls == 2 && stats.completion_calls == 1);
    assert(stats.cache_read_reports == 2 && stats.cache_write_reports == 1);
}
