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
