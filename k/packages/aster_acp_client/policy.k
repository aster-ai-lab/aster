// Pure guards shared by the interactive and headless ACP clients.
namespace tuipolicy;

// Outbound messages and queued replay lines both include a trailing LF.
fn line_fits(buffered: i64, bytes: i64) -> bool
    ensures capacity: result == (buffered >= 0 && bytes >= 0 && buffered + bytes + 1 <= 67108864)
{
    return buffered >= 0 && buffered < 67108864 && bytes >= 0 && bytes < 67108864 - buffered;
}

fn can_prompt(has_session: bool, active: bool) -> bool
    ensures idle_session: result == (has_session && !active)
{
    return has_session && !active;
}

fn current_reply(active: bool, pending: i64, received: i64) -> bool
    ensures pending_only: !result || (active && pending > 0)
    ensures reject_stale: pending == received || !result
    ensures deliver: !active || pending <= 0 || pending != received || result
{
    return active && received > 0 && pending == received;
}

fn permission_owner(active: bool, has_session: bool, same_session: bool) -> bool
    ensures live: !result || (active && has_session)
    ensures scoped: !same_session || result == (active && has_session)
    ensures reject_foreign: same_session || !result
{
    return active && has_session && same_session;
}

fn option_fits(count: i64) -> bool
    ensures advertised_limit: result == (count >= 0 && count + 1 <= 32)
{
    return count >= 0 && count < 32;
}

fn can_select(has_id: bool, same_id: bool, count: i64, index: i64) -> bool
    ensures current: !result || (has_id && same_id)
    ensures advertised: !result || (index >= 0 && index < count && count <= 32)
    ensures selectable: !has_id || !same_id || count > 32 || index < 0 || index >= count || result
{
    return has_id && same_id && count <= 32 && index >= 0 && index < count;
}

fn interruptible(active: bool, current: i64, previous: i64, control: i64, permission: bool) -> bool
    ensures live: !result || (active && current > 0)
    ensures exclusive: !result || (previous == 0 && control == 0 && !permission)
    ensures available: !active || current <= 0 || previous != 0 || control != 0 || permission || result
{
    return active && current > 0 && previous == 0 && control == 0 && !permission;
}

fn retired_reply(active: bool, previous: i64, current: i64, received: i64) -> bool
    ensures ordered: !result || (active && previous > 0 && previous < current)
    ensures unique: !result || (received == previous && received != current)
    ensures drain: !active || previous <= 0 || previous >= current || received != previous || result
{
    return active && previous > 0 && previous < current && received == previous;
}

// A bounded input batch must yield to the ACP and render branches.
fn input_wait(used: i64, quiet: i64, remaining: i64) -> i64
    ensures yield_batch: (used > 0 && used < 5000) || result == 0
    ensures elapsed: (quiet > 0 && remaining > 0) || result == 0
    ensures bounded: result >= 0 && (result == 0 || (result <= quiet && result <= remaining))
    ensures wait_quiet: used <= 0 || used >= 5000 || quiet <= 0 || quiet > remaining || result == quiet
    ensures wait_limit: used <= 0 || used >= 5000 || remaining <= 0 || remaining >= quiet || result == remaining
{
    if used <= 0 || used >= 5000 || quiet <= 0 || remaining <= 0 { return 0; }
    if quiet < remaining { return quiet; }
    return remaining;
}

fn multiline_input(keys: i64, text_after_enter: bool, crlf: bool) -> bool
    ensures literal_lines: keys < 3 || !text_after_enter || result
    ensures literal_pair: !crlf || result
    ensures keep_submit: !result || crlf || (keys >= 3 && text_after_enter)
{
    return crlf || (keys >= 3 && text_after_enter);
}

// Each bit belongs to its own mode. A pin that denies bypass cannot be
// relaxed by enabling auto approval.
fn mode_allowed(mode: i64, auto_enabled: bool, bypass_enabled: bool) -> bool
    ensures recognized: !result || (mode >= 0 && mode <= 3)
    ensures normal_or_plan: (mode != 0 && mode != 1) || result
    ensures auto_pin: mode != 2 || result == auto_enabled
    ensures bypass_pin: mode != 3 || result == bypass_enabled
{
    return mode == 0 || mode == 1 || (mode == 2 && auto_enabled) || (mode == 3 && bypass_enabled);
}

fn setting_reply(pending: i64, issued: i64, received: i64) -> bool
    ensures issued_control: !result || (pending > 0 && pending <= issued)
    ensures exact_control: !result || received == pending
    ensures consume_control: pending <= 0 || pending > issued || received != pending || result
{
    return pending > 0 && pending <= issued && received == pending;
}

fn form_reply(active: bool, pending: bool, has_id: bool, matches: bool) -> bool
    ensures open_form: !result || (active && pending)
    ensures same_request: !result || (has_id && matches)
    ensures deliver: !active || !pending || !has_id || !matches || result
{
    return active && pending && has_id && matches;
}

// Fields in document order followed by Accept and Decline.
fn form_step(count: i64, position: i64, forward: bool, wrap: bool) -> i64
    ensures bounds: result == -1 || (count >= 1 && count <= 64 && result >= 0 && result <= count + 1)
    ensures valid: count < 1 || count > 64 || position < 0 || position > count + 1 || result >= 0
    ensures advance: result < 0 || !forward || position >= count + 1 || result == position + 1
    ensures retreat: result < 0 || forward || position == 0 || result == position - 1
    ensures at_end: result < 0 || !forward || position != count + 1 ||
        ((wrap && result == 0) || (!wrap && result == position))
    ensures at_start: result < 0 || forward || position != 0 ||
        ((wrap && result == count + 1) || (!wrap && result == 0))
{
    if count < 1 || count > 64 || position < 0 || position > count + 1 { return -1; }
    if forward {
        if position < count + 1 { return position + 1; }
        return if wrap { 0 } else { position };
    }
    if position > 0 { return position - 1; }
    return if wrap { count + 1 } else { 0 };
}

fn confirmation_remaining(timeout: i64, elapsed: i64) -> i64
    ensures nonnegative: result >= 0
    ensures inactive: timeout > 0 || result == 0
    ensures expired: elapsed < timeout || result == 0
    ensures before_start: timeout <= 0 || elapsed > 0 || result == timeout
    ensures running: elapsed <= 0 || elapsed >= timeout || result == timeout - elapsed
{
    if timeout <= 0 || elapsed >= timeout { return 0; }
    if elapsed <= 0 { return timeout; }
    return timeout - elapsed;
}

// A local countdown alone can never evict a pending question.
fn confirmation_expiry(active: bool, session_matches: bool, request_matches: bool, has_tool: bool, tool_matches: bool) -> bool
    ensures owner: !result || (active && session_matches && request_matches)
    ensures correlated_tool: !result || (has_tool && tool_matches)
    ensures authoritative: !active || !session_matches || !request_matches || !has_tool || !tool_matches || result
{
    return active && session_matches && request_matches && has_tool && tool_matches;
}

fn resume_work(connected: bool, requested: bool, running: bool, unresolved: bool, stopping: bool, attempts: i64) -> bool
    ensures requested_by_server: !result || (connected && requested)
    ensures no_active_or_uncertain_work: !result || (!running && !unresolved && !stopping)
    ensures retry_budget: !result || (attempts >= 0 && attempts < 3)
    ensures recover_interruption: !connected || !requested || running || unresolved || stopping || attempts < 0 || attempts >= 3 || result
{
    return connected && requested && !running && !unresolved && !stopping && attempts >= 0 && attempts < 3;
}
