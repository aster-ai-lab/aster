// Keep the same result collection window as execute_search_tier in A.
namespace web;

fn engine_budget(ms: i64) -> i64
    ensures exhausted: ms > 0 || result == 0
    ensures positive: ms <= 0 || (result > 0 && result <= ms)
    ensures floor: ms <= 0 || ms > 101 || result == 1
    ensures reserve: ms <= 101 || result + 100 == ms
{
    if ms <= 0 { return 0; }
    if ms <= 101 { return 1; }
    return ms - 100;
}

// Preserve early transport and decoding failures, including caller cancellation.
fn engine_status(code: i64, spent: i64, budget: i64, cancelled: bool) -> i64
    ensures unchanged: (code == -2 || code == -3 || code == -6) || result == code
    ensures early: spent >= budget || result == code
    ensures cancellation: !cancelled || result == code
    ensures expired: cancelled || spent < budget || (code != -2 && code != -3 && code != -6) || result == -4
{
    if !cancelled && spent >= budget && (code == -2 || code == -3 || code == -6) { return -4; }
    return code;
}

// POSIX reports a read deadline as -3. WinHTTP can return -1 after its
// wait expires. Compare against the actual wait handed to the stream.
fn engine_read_failure(code: i64, waited: i64, limit: i64, cancelled: bool) -> i64
    ensures classification: result == -4 || result == -3
    ensures elapsed: cancelled || waited < limit || result == -4
    ensures explicit: cancelled || code != -3 || result == -4
    ensures early: waited >= limit || code == -3 || result == -3
    ensures cancellation: !cancelled || result == -3
{
    if !cancelled && (code == -3 || waited >= limit) { return -4; }
    return -3;
}

// Application failures have no HTTP failure status. Keep their internal
// identifiers negative so the metadata cannot invent a 4xx or 5xx response.
fn engine_rpc_error(code: i64, limited: bool, quota: bool, auth: bool, denied: bool) -> i64
    ensures internal: result >= -14 && result <= -9
    ensures throttle: !limited || result == -10
    ensures balance: limited || !quota || result == -11
    ensures credentials: limited || quota || !auth || result == -12
    ensures permission: limited || quota || auth || !denied || result == -13
    ensures server: limited || quota || auth || denied || (code != -32603 && (code < -32099 || code > -32000)) || result == -14
    ensures invalid: limited || quota || auth || denied || code == -32603 || (code >= -32099 && code <= -32000) || result == -9
{
    if limited { return -10; }
    if quota { return -11; }
    if auth { return -12; }
    if denied { return -13; }
    if code == -32603 || (code >= -32099 && code <= -32000) { return -14; }
    return -9;
}
