// The embedding host owns these counters. A child or extraction request
// competes for the same model capacity while its parent waits without a slot.
namespace modelpool;
import std;
import sync;
import .policy;

struct Pool {
    max_concurrency: i64 = 8,
    reserved: sync::AtomicI64 = sync::AtomicI64 { .. },
    waiting: sync::AtomicI64 = sync::AtomicI64 { .. },
}

fn init(pool: Pool&) -> bool {
    pool.reserved = sync::atomic_i64_new();
    pool.waiting = sync::atomic_i64_new();
    if pool.reserved.h == 0 || pool.waiting.h == 0 { close(pool); return false; }
    return true;
}

fn close(pool: Pool&) {
    if pool.waiting.h != 0 { sync::atomic_i64_free(pool.waiting); }
    if pool.reserved.h != 0 { sync::atomic_i64_free(pool.reserved); }
}

fn reserve(pool: const Pool&, token: sync::CancelToken) -> bool {
    if pool.reserved.h == 0 { return true; }
    sync::atomic_i64_fetch_add(pool.waiting, 1);
    defer sync::atomic_i64_fetch_add(pool.waiting, -1);
    loop {
        let n = sync::atomic_i64_load(pool.reserved);
        let cancelled = sync::cancel_token_is_canceled(token);
        if policy::reserve_generation(pool.max_concurrency, n, cancelled) &&
           sync::atomic_i64_cas(pool.reserved, n, n + 1) { return true; }
        if cancelled { return false; }
        sleep_ms(2);
    }
    return false;
}

fn release(pool: const Pool&) {
    if pool.reserved.h != 0 { sync::atomic_i64_fetch_add(pool.reserved, -1); }
}
