namespace sdk;
import std;
import sync;
import aster_core;
import .sdk;
import .sdk_governance;
import .queue;

struct LaneStatus {
    lane: i64 = 0,
    pending: i64 = 0,
    active: i64 = 0,
    max_concurrency: i64 = 0,
    handler_mode: i64 = lanes::INTERNAL,
}

struct SessionQueueStats {
    total_pending: i64 = 0,
    total_active: i64 = 0,
    external_pending: i64 = 0,
    lanes: LaneStatus[4] = [LaneStatus { .. }; 4],
}

fn set_lane_handler(app: Agent&, id: i64, lane: i64, settings: lanes::Handler) -> bool {
    if !governance_idle(app, id) || lane < lanes::CONTROL || lane > lanes::GENERATE || settings.mode < lanes::INTERNAL ||
       settings.mode > lanes::HYBRID || settings.timeout_ms < 1 || settings.timeout_ms > 604800000 { return false; }
    app.sessions[id].lanes.lanes[lane] = settings;
    return true;
}

fn pending_external_tasks(app: const Agent&, id: i64) -> u8[>..] {
    if !valid(app, id) { return str(""); }
    var items = str("[");
    let session = app.sessions[id];
    for task in app.external {
        if task.owner != id || !policy::accept_external(session.active, sync::cancel_token_is_canceled(session.cancel),
            task.epoch == session.epoch, true, clock_ns(), task.deadline) { continue; }
        if items.len > 1 { items.push(','); }
        items.append(task.data);
    }
    items.push(']');
    return items;
}

fn queue_stats(app: const Agent&, id: i64) -> SessionQueueStats, bool {
    var stats = SessionQueueStats { .. };
    if !valid(app, id) { return stats, false; }
    let s = app.sessions[id];
    for limit, i in [2, 4, 2, 1] {
        stats.lanes[i].lane = i;
        stats.lanes[i].handler_mode = s.lanes.lanes[i].mode;
        stats.lanes[i].max_concurrency = limit;
    }
    if s.generating { stats.lanes[lanes::GENERATE].active++; }
    if s.active && !s.admitted {
        let lane = if s.control.active { lanes::GENERATE } else { lanes::EXECUTE };
        stats.lanes[lane].pending++;
    }
    for call in app.active_calls {
        if call.owner == id && call.epoch == s.epoch { stats.lanes[lanes::for_tool(call.name)].active++; }
    }
    for entry in app.external {
        if entry.owner == id && policy::accept_external(s.active, sync::cancel_token_is_canceled(s.cancel),
            entry.epoch == s.epoch, true, clock_ns(), entry.deadline) { stats.external_pending++; }
    }
    for lane in stats.lanes { stats.total_active += lane.active; stats.total_pending += lane.pending; }
    return stats, true;
}

fn set_concurrency(app: Agent&, tasks: i64, models: i64) -> bool {
    if app.closed || app.active > 0 || app.pool.reserved.h == 0 || tasks < 1 || tasks > 128 ||
       models < 1 || models > 128 { return false; }
    app.scheduler.max_active = tasks;
    app.pool.max_concurrency = models;
    return true;
}

fn set_task_priority(app: Agent&, id: i64, priority: i64) -> bool {
    if !valid(app, id) || app.sessions[id].active || policy::task_rank(priority, 0) < 0 { return false; }
    app.sessions[id].priority = priority;
    return true;
}

fn task_scheduler_stats(app: const Agent&, id: i64) -> workqueue::Stats, bool {
    if !valid(app, id) { return workqueue::Stats { closed: true, .. }, false; }
    return app.scheduler, true;
}

fn task_scheduler_health(app: const Agent&, id: i64) -> workqueue::Stats, bool {
    return task_scheduler_stats(app, id);
}

fn model_generation_pool_health(app: const Agent&, id: i64) -> workqueue::PoolHealth, bool {
    if !valid(app, id) || app.pool.reserved.h == 0 { return workqueue::PoolHealth { .. }, false; }
    let reserved = sync::atomic_i64_load(app.pool.reserved);
    let waiting = sync::atomic_i64_load(app.pool.waiting);
    return workqueue::PoolHealth { local_max_concurrency: app.pool.max_concurrency, local_reserved: reserved,
        local_available: app.pool.max_concurrency - reserved, local_pending: waiting }, true;
}

fn model_middleware_health(app: const Agent&, id: i64) -> workqueue::Middleware, bool {
    if !valid(app, id) { return workqueue::Middleware { .. }, false; }
    return app.sessions[id].middleware, true;
}
