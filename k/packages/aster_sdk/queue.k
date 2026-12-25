// Workers wait for admission before touching the workspace or provider.
// The dispatcher owns the queue and breaks ties in insertion order.
namespace workqueue;
import std;
import sync;
import aster_core;

const URGENT = 0;
const INTERACTIVE = 1;
const FOREGROUND = 2;
const BACKGROUND = 3;
const MAINTENANCE = 4;
const PROMOTION_NS = 30000000000;

struct Middleware {
    provider_calls: i64 = 0,
    usage_recorded: i64 = 0,
    completion_calls: i64 = 0,
    streaming_calls: i64 = 0,
    failed_calls: i64 = 0,
    input_tokens: i64 = 0,
    output_tokens: i64 = 0,
    cached_tokens: i64 = 0,
    cache_write_tokens: i64 = 0,
    cache_read_reports: i64 = 0,
    cache_write_reports: i64 = 0,
}

struct PoolHealth {
    local_max_concurrency: i64 = 0,
    local_reserved: i64 = 0,
    local_available: i64 = 0,
    local_pending: i64 = 0,
}

fn record(metrics: Middleware&, usage: const agent::Usage&, streaming: bool) {
    metrics.provider_calls += usage.calls;
    if streaming { metrics.streaming_calls += usage.calls; }
    else { metrics.completion_calls += usage.calls; }
    metrics.failed_calls += usage.errors;
    if !usage.incomplete { metrics.usage_recorded += usage.calls; }
    metrics.input_tokens += usage.input;
    metrics.output_tokens += usage.output;
    metrics.cached_tokens += usage.cached;
    metrics.cache_write_tokens += usage.cache_written;
    metrics.cache_read_reports += usage.cache_reports;
    metrics.cache_write_reports += usage.write_reports;
}

struct Ticket {
    owner: i64,
    priority: i64,
    queued: i64,
    cancel: sync::CancelToken,
}

struct Stats {
    max_active: i64 = 8,
    active: i64 = 0,
    pending: i64 = 0,
    active_by_priority: i64[5] = [0; 5],
    pending_by_priority: i64[5] = [0; 5],
    closed: bool = false,
    admitted: i64 = 0,
    released: i64 = 0,
    cancelled: i64 = 0,
    rejected: i64 = 0,
    aging_promotions: i64 = 0,
    peak_active: i64 = 0,
    total_wait_micros: i64 = 0,
}

fn enqueue(queue: Ticket[>..]&, stats: Stats&, ticket: const Ticket&) {
    queue.push(copy(ticket));
    stats.pending++;
    stats.pending_by_priority[ticket.priority]++;
}

fn select(queue: const Ticket[:], now: i64, cancelled: bool) -> i64 {
    var chosen = -1;
    var rank = 5;
    for job, i in queue {
        if sync::cancel_token_is_canceled(job.cancel) != cancelled { continue; }
        if cancelled { return i; }
        let p = policy::task_rank(job.priority, max(0, now - job.queued) / PROMOTION_NS);
        if p >= 0 && p < rank { rank = p; chosen = i; }
    }
    return chosen;
}

fn take(queue: Ticket[>..]&, stats: Stats&, index: i64, now: i64, cancelled: bool) -> Ticket {
    let item = queue[index];
    for i in index+1..queue.len { queue[i-1] = queue[i]; }
    queue.pop();
    let level = item.priority;
    stats.pending--;
    stats.pending_by_priority[level]--;
    if cancelled { stats.cancelled++; }
    else {
        let delay = max(0, now - item.queued);
        stats.aging_promotions += level - policy::task_rank(level, delay / PROMOTION_NS);
        stats.total_wait_micros += delay / 1000;
        stats.admitted++;
        stats.active++;
        stats.active_by_priority[level]++;
        stats.peak_active = max(stats.peak_active, stats.active);
    }
    return item;
}

fn release(stats: Stats&, priority: i64, cancelled: bool) {
    stats.released++;
    if cancelled { stats.cancelled++; }
    stats.active--;
    stats.active_by_priority[priority]--;
}
