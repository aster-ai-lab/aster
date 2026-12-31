// Pure transition predicates. The ACP reader, scheduler and executor share these.
namespace policy;

fn frame_fits(buffered: i64, incoming: i64) -> bool
    ensures exact: result == (buffered >= 0 && incoming >= 0 && buffered + incoming <= 67108864)
{
    return buffered >= 0 && buffered <= 67108864 && incoming >= 0 && incoming <= 67108864 - buffered;
}

fn can_queue(waiting: i64) -> bool
    ensures capacity: result == (waiting >= 0 && waiting + 1 <= 32)
{
    return waiting >= 0 && waiting < 32;
}

fn index_complete(partial: bool, chunks: i64) -> bool
    ensures no_partial: !result || !partial
    ensures bounded: !result || (chunks > 0 && chunks <= 100000)
    ensures complete: partial || chunks < 1 || chunks > 100000 || result
{
    return !partial && chunks > 0 && chunks <= 100000;
}

// A cancelled snapshot can end at the request while its verified journal
// already contains observations. -1 means legacy history, -2 rejects the cut.
fn recovery_cut(saved: i64, total: i64, request: i64, at_request: bool) -> i64
    ensures reject: (result == -2) == (saved < -1 || saved > total || request < 1 || request > total)
    ensures bounded: result == -2 || (result >= -1 && result <= saved)
    ensures rollback: result == -2 || !at_request || request > saved || result == request
    ensures preserve: result == -2 || (at_request && request <= saved) || result == saved
{
    if saved < -1 || saved > total || request < 1 || request > total { return -2; }
    if at_request && request <= saved { return request; }
    return saved;
}

// Only a confirmed process-tree stop has a terminal cause. A simultaneous
// cancellation wins over expiry, and a failed poll is never a settled stop.
fn command_stop(cancelled: bool, expired: bool, settled: bool) -> i64
    ensures cancellation: (result == -3) == (settled && cancelled)
    ensures timeout: (result == -2) == (settled && !cancelled && expired)
    ensures unknown: (result == -1) == (!settled || (!cancelled && !expired))
{
    if !settled { return -1; }
    if cancelled { return -3; }
    if expired { return -2; }
    return -1;
}

// A cancellation arriving during post-tool observation stops the turn,
// but cannot change an already settled shell outcome.
fn receipt_cancelled(shell: bool, status: i64, cancelled: bool) -> bool
    ensures stopped: !shell || status != -3 || result
    ensures settled: !shell || (status != -2 && status < 0) || !result
    ensures other: (shell && (status == -3 || status == -2 || status >= 0)) || result == cancelled
{
    if shell && status == -3 { return true; }
    if shell && (status == -2 || status >= 0) { return false; }
    return cancelled;
}

// A loaded checkpoint is inclusive. Legacy projections have no known cut.
fn replay_after_cut(row_end: i64, saved: i64, total: i64) -> bool
    ensures bounded: !result || (row_end > 0 && row_end <= total && saved >= -1)
    ensures no_duplicates: row_end > saved || !result
    ensures preserve_suffix: saved < -1 || row_end <= 0 || row_end > total || row_end <= saved || result
{
    return saved >= -1 && row_end > 0 && row_end <= total && row_end > saved;
}

fn cancel_waiter(same_session: bool, urgent: bool, already: bool) -> bool
    ensures sticky: !already || result
    ensures no_cross_session: same_session || result == already
    ensures ordinary_survives: urgent || result == already
    ensures preempt: !same_session || !urgent || result
{
    return already || (same_session && urgent);
}

fn next_waiter(same_session: bool, chosen: bool, urgent: bool, selected_urgent: bool) -> bool
    ensures scope: !result || same_session
    ensures first: chosen || !same_session || result
    ensures fifo: !chosen || !result || (urgent && !selected_urgent)
    ensures priority: !same_session || !urgent || selected_urgent || result
{
    return same_session && (!chosen || (urgent && !selected_urgent));
}

fn observe_run(opted_in: bool, length: i64, valid: bool) -> bool
    ensures private: !result || (opted_in && valid)
    ensures bounded: !result || (length > 0 && length <= 128)
    ensures available: !opted_in || !valid || length <= 0 || length > 128 || result
{
    return opted_in && length > 0 && length <= 128 && valid;
}

fn reclaimable(expired: bool, held: bool, force: bool, mounted: bool, safe: bool, current: bool, dry_run: bool) -> bool
    ensures no_simulation: !dry_run || !result
    ensures no_unsafe_removal: !result || (expired && !mounted && safe && current)
    ensures liveness: !result || (!held || force)
    ensures force_only_releases_holds: !safe || !current || mounted || !expired || dry_run || !force || result
{
    return expired && (force || !held) && !mounted && safe && current && !dry_run;
}

fn cancel_matches(active: bool, session_matches: bool, pinned: bool, prompt_matches: bool) -> bool
    ensures only_owner: result == (active && session_matches && (!pinned || prompt_matches))
{
    if !active || !session_matches { return false; }
    if pinned { return prompt_matches; }
    return true;
}

// 1 selects the exact ID, 2 the single live match, 3 a closed one.
// 0 is unknown and -1 is ambiguous. The caller counts only the owner's jobs.
fn child_lookup(exact: bool, running: i64, finished: i64) -> i64
    requires counts: running >= 0 && finished >= 0
    ensures identity: (result == 1) == exact
    ensures unique_live: (result == 2) == (!exact && running == 1)
    ensures unique_closed: (result == 3) == (!exact && running == 0 && finished == 1)
    ensures absent: (result == 0) == (!exact && running == 0 && finished == 0)
    ensures ambiguous: (result == -1) == (!exact && (running > 1 || (running == 0 && finished > 1)))
{
    if exact { return 1; }
    if running == 1 { return 2; }
    if running > 1 { return -1; }
    if finished == 1 { return 3; }
    if finished > 1 { return -1; }
    return 0;
}

fn child_batch_ok(count: i64, succeeded: i64, partial: bool, threshold: i64, cancelled: bool) -> bool
    ensures populated: !result || (count >= 1 && count <= 32 && succeeded >= 1 && succeeded <= count)
    ensures no_cancel: !cancelled || !result
    ensures strict: !result || partial || (succeeded == count && threshold == 0)
    ensures early: !result || threshold <= succeeded
    ensures default_partial: !partial || threshold != 0 || count < 1 || count > 32 || cancelled || succeeded < 1 || succeeded > count || result
{
    if cancelled || count < 1 || count > 32 || succeeded < 1 || succeeded > count || threshold < 0 { return false; }
    if !partial { return threshold == 0 && succeeded == count; }
    return threshold <= succeeded;
}

// Action classes: 0 local read, 1 workspace change, 2 host execution,
// 3 network grant. Decisions: -1 deny, 0 ask, 1 allow.
fn access(mode: i64, action: i64, denied: bool, granted: bool) -> i64
    ensures decision: -1 <= result && result <= 1
    ensures deny_wins: !denied || result == -1
    ensures plan: mode != 1 || action == 0 || result == -1
    ensures host: action != 2 || result != 1 || mode == 3 || granted
    ensures network: action != 3 || result != 1 || granted
    ensures invalid: (mode >= 0 && mode <= 3 && action >= 0 && action <= 3) || result == -1
{
    if denied || mode < 0 || mode > 3 || action < 0 || action > 3 { return -1; }
    if action == 0 { return 1; }
    if mode == 1 { return -1; }
    if granted || (mode >= 2 && action == 1) || (mode == 3 && action == 2) { return 1; }
    return 0;
}

// Only an interactive YOLO selection supplies per-call consent. Unattended
// runs may default to mode 3 without any such selection.
fn automatic_grant(mode: i64, unattended: bool, review: bool) -> bool
    ensures scope: !result || (mode == 3 && !unattended && !review)
    ensures automatic: mode != 3 || unattended || review || result
{
    return mode == 3 && !unattended && !review;
}

// A trusted host can approve its own outer call. Nested batch/JavaScript
// calls and privileged shell requests still use their own authorization.
fn host_grant(direct: bool, approved: bool, same_call: bool, network: bool, escalate: bool) -> bool
    ensures scope: !result || (direct && approved && same_call)
    ensures no_elevation: !result || (!network && !escalate)
    ensures ordinary: !direct || !approved || !same_call || network || escalate || result
{
    if !direct || !approved || !same_call { return false; }
    return !network && !escalate;
}

fn worker_files(implementation: bool, foreground: bool, mode: i64) -> bool
    ensures authority: !result || (implementation && foreground)
    ensures parent: !result || (mode == 2 || mode == 3)
    ensures permitted: !implementation || !foreground || (mode != 2 && mode != 3) || result
{
    return implementation && foreground && (mode == 2 || mode == 3);
}

fn task_rank(priority: i64, promotions: i64) -> i64
    ensures valid: (priority < 0 || priority > 4 || promotions < 0) || (result >= 0 && result <= priority)
    ensures initial: priority < 0 || priority > 4 || promotions != 0 || result == priority
    ensures mature: priority < 0 || priority > 4 || promotions < priority || result == 0
    ensures invalid: (priority >= 0 && priority <= 4 && promotions >= 0) || result == -1
{
    if priority < 0 || priority > 4 || promotions < 0 { return -1; }
    if promotions >= priority { return 0; }
    return priority - promotions;
}

fn reserve_generation(limit: i64, reserved: i64, cancelled: bool) -> bool
    ensures capacity: !result || (reserved >= 0 && reserved < limit)
    ensures cancellable: !cancelled || !result
    ensures progress: reserved < 0 || reserved >= limit || cancelled || result
{
    return !cancelled && reserved >= 0 && reserved < limit;
}

fn accept_external(active: bool, cancelled: bool, scope: bool, same_key: bool, now: i64, deadline: i64) -> bool
    ensures live: !result || (active && !cancelled && now < deadline)
    ensures scope_check: !result || (scope && same_key)
    ensures ready: !active || cancelled || !scope || !same_key || now >= deadline || result
{
    return active && !cancelled && scope && same_key && now < deadline;
}

fn host_decision(delivered: bool, cancelled: bool, budget: bool, action: i64) -> bool
    ensures received: !result || (delivered && !cancelled)
    ensures budget_decision: !budget || !result || (action == 0 || action == 3)
    ensures hook_decision: budget || !result || (action == 0 || action == 2)
    ensures deny_wins: action != 1 || !result
    ensures allow: !delivered || cancelled || action != 0 || result
{
    if !delivered || cancelled { return false; }
    return action == 0 || (budget && action == 3) || (!budget && action == 2);
}

fn verification_passed(settled: bool, exit_code: i64, expected: i64) -> bool
    ensures executed: !result || (settled && exit_code >= 0)
    ensures matches: !result || exit_code == expected
    ensures accepted: !settled || expected < 0 || exit_code != expected || result
{
    return settled && exit_code >= 0 && exit_code == expected;
}

fn permission_reply(active: bool, same_request: bool, cancelled: bool, selected_allow: bool) -> bool
    ensures exact: result == (active && same_request && !cancelled && selected_allow)
{
    if cancelled || !active || !same_request { return false; }
    return selected_allow;
}

fn accept_control(active: bool, identity: bool, current: bool, on_time: bool, pending: i64) -> bool
    ensures target: !result || (active && identity && current && on_time)
    ensures bounded: !result || (pending >= 0 && pending < 64)
    ensures admission: !active || !identity || !current || !on_time || pending < 0 || pending >= 64 || result
{
    return active && identity && current && on_time && pending >= 0 && pending < 64;
}

// 0 accepted, 1 applied, 2 settled on close, 3 rejected at a safe point.
fn control_result(previous: i64, applied: bool, ended: bool) -> i64
    ensures irrevocable: previous == 0 || result == previous
    ensures applied_once: previous != 0 || ((result == 1) == applied)
    ensures settled: previous != 0 || applied || !ended || result == 2
    ensures refused: previous != 0 || applied || ended || result == 3
{
    if previous != 0 { return previous; }
    if applied { return 1; }
    return if ended { 2 } else { 3 };
}

fn tool_capacity(limit: i64, used: i64, requested: i64) -> bool
    ensures bounded: !result || (limit == 0 || used + requested <= limit)
    ensures exact: result == (used >= 0 && requested > 0 && (limit == 0 || used + requested <= limit))
{
    return used >= 0 && requested > 0 && (limit == 0 || (limit >= used && requested <= limit - used));
}

fn remaining_budget(limit: i64, used: i64) -> i64
    ensures bounds: result >= 0 && (limit < 0 || result <= limit)
    ensures difference: (limit <= used || used < 0) || result == limit - used
    ensures exhausted: (used >= 0 && limit > used) || result == 0
{
    if used < 0 || limit <= used { return 0; }
    return limit - used;
}

// An explicit caller limit is authoritative. The defaults keep interactive
// and unattended runs bounded when the caller leaves the option unset.
fn turn_limit(requested: i64, unattended: bool) -> i64
    ensures positive: result > 0
    ensures explicit: requested <= 0 || result == requested
    ensures default: requested > 0 || result == (if unattended { 256 } else { 64 })
{
    if requested > 0 { return requested; }
    return if unattended { 256 } else { 64 };
}

// Header retries and interrupted event streams have separate budgets.
fn retry(status: i64, attempts: i64, max_retries: i64, cancelled: bool, started: bool) -> bool
    ensures bounded: !result || (attempts > 0 && attempts <= max_retries && max_retries <= 100)
    ensures stopped: !result || (!cancelled && !started)
    ensures transient_only: !result || (status == 0 || status == 408 || status == 429 || status == 500 || status == 502 || status == 503 || status == 504 || status == 529)
    ensures retry_503: !(status == 503 && !cancelled && !started && attempts > 0 && attempts <= max_retries && max_retries <= 100) || result
{
    if cancelled || started || attempts <= 0 || attempts > max_retries || max_retries > 100 { return false; }
    return status == 0 || status == 408 || status == 429 || status == 500 || status == 502 || status == 503 || status == 504 || status == 529;
}

// Only interrupted generations whose result has not crossed the model-turn
// commit boundary can be discarded. No tool is dispatched inside the reader.
fn restart_stream(attempt: i64, interrupted: bool, finished: bool, cancelled: bool) -> bool
    ensures bounded: !result || (attempt >= 1 && attempt <= 2)
    ensures uncommitted: !result || (interrupted && !finished && !cancelled)
    ensures recover: !(interrupted && !finished && !cancelled && attempt >= 1 && attempt <= 2) || result
{
    if finished || cancelled || !interrupted { return false; }
    return attempt == 1 || attempt == 2;
}

// One recovery budget shared by thinking-only output and an incomplete
// single write. The caller checks this before admitting any tool from the batch.
fn retry_limited(retried: bool, exhausted: bool, cancelled: bool, terminal: bool, limited: bool,
                 refused: bool, status: i64, remaining: i64, accepted: bool, calls: i64,
                 write: bool, text: bool, thought: bool) -> bool
    ensures one_attempt: !result || (!retried && !exhausted && remaining > 0 && !cancelled)
    ensures limit_only: !result || (terminal && limited && !refused && status == 200)
    ensures no_executed_action: !result || ((accepted && calls == 0 && !text && thought) || (!accepted && calls == 1 && write))
    ensures recover: retried || exhausted || cancelled || !terminal || !limited || refused || status != 200 || remaining <= 0 ||
                     !((accepted && calls == 0 && !text && thought) || (!accepted && calls == 1 && write)) || result
{
    if retried || exhausted || cancelled || remaining <= 0 { return false; }
    if !terminal || !limited || refused || status != 200 { return false; }
    if accepted { return calls == 0 && !text && thought; }
    return calls == 1 && write;
}

fn question_allowed(asked: i64, unattended: bool, cancelled: bool) -> bool
    ensures exact: result == (asked >= 0 && asked < 3 && !unattended && !cancelled)
{
    if unattended || cancelled { return false; }
    return 0 <= asked && asked < 3;
}

fn can_append(current: i64, add: i64, limit: i64) -> bool
    ensures exact: result == (current >= 0 && add >= 0 && current + add <= limit)
{
    if current < 0 || current > limit || add < 0 { return false; }
    return add <= limit - current;
}

fn valid_fragment(slot: i64, pieces: i64) -> bool
    ensures bounded: result == (0 <= slot && slot < 64 && 0 <= pieces && pieces < 131072)
{
    return slot >= 0 && slot < 64 && pieces >= 0 && pieces < 131072;
}

// A new goal slice can only run after a failure before the first output.
fn resume_slice(goal: bool, status: i64, no_completions: bool, unchanged: bool, cancelled: bool) -> bool
    ensures no_replay: !result || (goal && no_completions && unchanged && !cancelled)
    ensures transient: !result || (status == 0 || status == 408 || status == 429 || status == 500 || status == 502 || status == 503 || status == 504 || status == 529)
    ensures permanent: status != 401 || !result
{
    if !goal || !no_completions || !unchanged || cancelled { return false; }
    return status == 0 || status == 408 || status == 429 || status == 500 || status == 502 || status == 503 || status == 504 || status == 529;
}

fn remember(active: bool, eligible: bool, selected: bool, denied: bool, read_only: bool, cancelled: bool) -> bool
    ensures explicit: !result || (active && eligible && selected)
    ensures restrictions: !result || (!denied && !read_only && !cancelled)
    ensures complete: !(active && eligible && selected && !denied && !read_only && !cancelled) || result
{
    if !active || denied || cancelled || read_only { return false; }
    return eligible && selected;
}

// 0 execute, 1 request an alternative, 2 stop this execution authority.
fn repeated_observation(seen: i64, refused: i64) -> i64
    ensures bounded_observation: result >= 0 && result <= 2
    ensures fresh_observation: seen >= 3 || result == 0
    ensures bounded_recovery: seen < 3 || refused <= 0 || result == 2
    ensures limited_reads: seen < 3 || result != 0
{
    if seen < 3 { return 0; }
    if refused <= 0 { return 1; }
    return 2;
}

// A successful watched call is recovery progress even when the workspace
// snapshot is partial. The effect delta keeps the observation incomplete, but
// a later denial must start a fresh refusal cycle instead of inheriting this
// already-settled call.
fn clears_refusal_after_success(success: bool, watched: bool, partial: bool) -> bool
    ensures transition: result == (success && (watched || !partial))
{
    if !success { return false; }
    return watched || !partial;
}

// A recoverable background observation blocks a success claim, but it must not
// replace a cancellation or an already-recorded hard failure.
fn recovery_stop(reason: const u8[:], unresolved: bool) -> const u8[:] {
    if unresolved && reason != "error" && reason != "cancelled" { return "unresolved"; }
    return reason;
}

fn model_window(declared: i64, documented: i64) -> i64
    ensures positive: result > 0
    ensures explicit_first: declared <= 0 || result == declared
    ensures known: declared > 0 || documented <= 0 || result == documented
    ensures unknown: declared > 0 || documented > 0 || result == 128000
{
    if declared > 0 { return declared; }
    if documented > 0 { return documented; }
    return 128000;
}

fn hostable(window: i64) -> bool
    ensures floor: result == (window >= 12288)
{
    return window >= 12288;
}

fn near_context_limit(limit: i64, used: i64) -> bool
    ensures valid_window: !result || (limit > 0 && used > 0)
    ensures overflow: limit <= 0 || used < limit || result
{
    if limit <= 0 || used <= 0 { return false; }
    return used >= limit - limit / 5;
}

fn verification_gate(mutated: bool, settled: bool, clean: bool, exit_code: i64, explicit_check: bool) -> bool
    ensures correct: result == (mutated && settled && clean && exit_code == 0 && explicit_check)
{
    return mutated && settled && clean && exit_code == 0 && explicit_check;
}

// A successful checker may itself produce an artifact. Only a host suite
// covering the complete final mutation set can attest such a run.
fn suite_admission(command: bool, complete: bool, covered: bool, current: bool, deliverables: i64) -> bool
    ensures exact: !result || (command && complete && current)
    ensures coverage: !result || (covered && deliverables > 0)
    ensures accepts: result == (command && complete && covered && current && deliverables > 0)
{
    return command && complete && covered && current && deliverables > 0;
}

fn admit_goal(achieved: bool, valid: bool, outstanding: bool, has_change: bool, verified: bool, stopped: bool) -> bool
    ensures positive: !result || (achieved && valid && !outstanding && !stopped)
    ensures checked: !result || !has_change || verified
    ensures complete: result == (valid && achieved && !outstanding && (!has_change || verified) && !stopped)
{
    if stopped || !valid || !achieved || outstanding { return false; }
    return !has_change || verified;
}

fn advance_goal(quiet: i64, slices: i64, cancelled: bool, elapsed_ms: i64) -> bool
    ensures bounded_quiet: !result || (quiet >= 0 && quiet < 3)
    ensures bounded_slices: !result || (slices >= 0 && slices < 1000)
    ensures deadline: !result || (elapsed_ms >= 0 && elapsed_ms < 86400000)
    ensures cancel_wins: !cancelled || !result
{
    return !cancelled && quiet >= 0 && quiet < 3 && slices >= 0 && slices < 1000 &&
        elapsed_ms >= 0 && elapsed_ms < 86400000;
}

fn allow_next_slice(quiet: i64, slices: i64, cancelled: bool) -> bool
    ensures bounded_quiet: !result || (quiet >= 0 && quiet < 3)
    ensures bounded_slices: !result || (slices >= 0 && slices < 32)
    ensures cancel_wins: !cancelled || !result
{
    return !cancelled && quiet >= 0 && quiet < 3 && slices >= 0 && slices < 32;
}

// 0 narrative, 1 verified, 2 advisory unverified, 3 strict failure,
// 4 prior unresolved verification, 5 cancelled.
fn verdict(mutated: bool, verified: bool, incomplete: bool, strict: bool, prior: bool, cancelled: bool) -> i64
    ensures bounds: result >= 0 && result <= 5
    ensures cancel: (result == 5) == cancelled
    ensures proof: (result == 1) == (verified && !cancelled && !incomplete)
    ensures strict_check: !strict || (!mutated && !incomplete) || result == 1 || result == 3 || result == 5
    ensures no_false_success: !incomplete || result != 1
    ensures prior_check: !prior || !strict || result != 0
    ensures advisory: strict || (result != 3 && result != 4)
    ensures narrative: result != 0 || (!mutated && !incomplete && !verified)
{
    if cancelled { return 5; }
    if verified && !incomplete { return 1; }
    if mutated || incomplete { return if strict { 3 } else { 2 }; }
    if strict && prior { return 4; }
    return 0;
}

// A turn.complete fact closes the evidence window. Only a narrative,
// verified result or an explicitly advisory verdict can do so.
fn may_complete(decision: i64, cancelled: bool) -> bool
    ensures cancellation: !cancelled || !result
    ensures blocked: (decision != 3 && decision != 4 && decision != 5) || !result
    ensures closed: result == (!cancelled && (decision == 0 || decision == 1 || decision == 2))
{
    return !cancelled && decision >= 0 && decision <= 2;
}

fn attest(disk_requested: bool, edit: bool, committed: bool, observed: bool, content_equal: bool, remaining: bool, incomplete: bool) -> bool
    ensures requested: !result || (disk_requested && edit && committed)
    ensures no_other_changes: !result || (observed && content_equal && !remaining && !incomplete)
    ensures sufficient: result == (disk_requested && edit && committed && observed && content_equal && !remaining && !incomplete)
{
    return disk_requested && edit && committed && observed && content_equal && !remaining && !incomplete;
}

fn publish_structured(finished: bool, denied: bool, conforms: bool) -> bool
    ensures completed: !result || finished
    ensures no_denials: !result || !denied
    ensures validated: !result || conforms
    ensures sufficient: result == (finished && !denied && conforms)
{
    return finished && !denied && conforms;
}

fn desktop_capability(advertised: bool, per_turn: bool, requested: bool, interactive: bool, review: bool) -> bool
    ensures explicit: !result || (advertised && interactive && !review)
    ensures turn_isolated: !per_turn || requested || !result
    ensures sufficient: result == (advertised && (!per_turn || requested) && interactive && !review)
{
    return advertised && (!per_turn || requested) && interactive && !review;
}

fn desktop_step(registered: bool, visual: bool, stopped: bool, fresh: bool, input: bool, cancelled: bool) -> bool
    ensures no_input_without_view: !result || !input || fresh
    ensures authorized: !result || (registered && visual && !stopped && !cancelled)
    ensures admitted: result == (registered && visual && !stopped && (!input || fresh) && !cancelled)
{
    return registered && visual && !stopped && (!input || fresh) && !cancelled;
}

fn retain_turn(enabled: bool, interactive: bool, completed: bool, original: bool, populated: bool, cancelled: bool) -> bool
    ensures configured: !result || (enabled && interactive)
    ensures no_replay: !result || (completed && original && populated && !cancelled)
    ensures admission: result == (enabled && interactive && completed && original && populated && !cancelled)
{
    return enabled && interactive && completed && original && populated && !cancelled;
}

fn retain_item(typed: bool, relevant: bool, private: bool, supported: bool, remaining: i64, cancelled: bool) -> bool
    ensures no_secret: !result || !private
    ensures grounded: !result || (typed && relevant && supported)
    ensures bounded: !result || (remaining > 0 && remaining <= 10 && !cancelled)
    ensures admission: result == (typed && relevant && !private && supported && remaining > 0 && remaining <= 10 && !cancelled)
{
    return typed && relevant && !private && supported && remaining > 0 && remaining <= 10 && !cancelled;
}

// Emit only after the requested digest (if any) and the observed byte
// count have been checked. A matching file version never grants overwrite.
fn publish_download(bytes: i64, budget: i64, verified: bool, current: bool, exists: bool, overwrite: bool, cancelled: bool, expired: bool) -> bool
    ensures size_limit: !result || (bytes >= 0 && bytes <= budget && budget > 0 && budget <= 8589934592)
    ensures complete: !result || (current && verified && !cancelled && !expired)
    ensures conflict: !result || !exists || overwrite
    ensures admitted: result == (bytes >= 0 && bytes <= budget && budget > 0 && budget <= 8589934592 && current && verified && (!exists || overwrite) && !cancelled && !expired)
{
    if budget < 1 || budget > 8589934592 || bytes < 0 || bytes > budget { return false; }
    if cancelled || expired || !verified || !current { return false; }
    return !exists || overwrite;
}

fn edit_count_ok(count: i64, has_expected: bool, expected: i64, has_limit: bool, limit: i64) -> bool
    ensures nonzero: !result || count > 0
    ensures exact: !result || !has_expected || count == expected
    ensures bounded: !result || !has_limit || count <= limit
    ensures admitted: result == (count > 0 && (!has_expected || count == expected) && (!has_limit || count <= limit))
{
    if count <= 0 || (has_expected && expected != count) { return false; }
    return !has_limit || count <= limit;
}

fn parallel_batch(independent: bool, count: i64, limit: i64, cancelled: bool) -> bool
    ensures eligible: !result || (independent && !cancelled)
    ensures limits: !result || (count >= 2 && count <= 32 && limit >= 2 && limit <= 16)
    ensures admitted: result == (independent && !cancelled && count > 1 && count <= 32 && limit > 1 && limit <= 16)
{
    return independent && !cancelled && count > 1 && count <= 32 && limit > 1 && limit <= 16;
}

fn script_call(allowed: bool, advertised: bool, readonly: bool, changes: bool, count: i64, limit: i64, expired: bool) -> bool
    ensures permission: !result || (allowed && advertised && !expired)
    ensures no_escalation: !result || !readonly || !changes
    ensures quota: !result || (count >= 0 && count < limit && limit <= 10000)
    ensures exact: result == (allowed && advertised && (!readonly || !changes) && !expired && count >= 0 && count < limit && limit <= 10000)
{
    return allowed && advertised && (!readonly || !changes) && !expired && count >= 0 && count < limit && limit <= 10000;
}

// first is the oldest retained event. When all were evicted it equals
// the cumulative event count. The cursor is exclusive, with -1 for none.
fn retention_gap(first: i64, total: i64, after: i64) -> bool
    ensures valid: !result || (after >= -1 && first > 0 && first <= total)
    ensures past_end: after < total || !result
    ensures exact: result == (after >= -1 && first <= total && after + 1 < first)
{
    return after >= -1 && first > 0 && first <= total && after < first - 1;
}

fn fits_run_window(first: i64, total: i64, bytes: i64, max_events: i64, max_bytes: i64) -> bool
    ensures indexes: !result || (first >= 0 && total >= first && total - first <= max_events)
    ensures memory: !result || (bytes >= 0 && bytes <= max_bytes)
    ensures exact: result == (first >= 0 && total >= first && total - first <= max_events && bytes >= 0 && bytes <= max_bytes)
{
    return first >= 0 && total >= first && total - first <= max_events && bytes >= 0 && bytes <= max_bytes;
}

fn observation_time(previous: i64, now: i64) -> i64
    ensures monotonic: result >= previous
    ensures current: result >= now
    ensures unchanged_or_real: result == previous || result == now
{
    return if previous > now { previous } else { now };
}

fn on_page(index: i64, offset: i64, limit: i64) -> bool
    ensures valid: !result || (offset >= 0 && index >= offset && limit > 0 && limit <= 1000)
    ensures bounded: !result || index - offset < limit
    ensures complete: result == (offset >= 0 && limit >= 1 && limit <= 1000 && index >= offset && index - offset < limit)
{
    return offset >= 0 && limit > 0 && limit <= 1000 && index >= offset && index - offset < limit;
}

fn room_for_output(count: i64, used: i64, size: i64) -> bool
    ensures retained: !result || (count >= 0 && count + 1 <= 256 && used >= 0 && size >= 0 && used + size <= 16777216)
    ensures capacity: result == (count >= 0 && count < 256 && used >= 0 && size >= 0 && used + size <= 16777216)
{
    return count >= 0 && count < 256 && used >= 0 && used <= 16777216 && size >= 0 && size <= 16777216 - used;
}

fn routine_access(installed: bool, public_read: bool, bounded_git: bool, elevated: bool) -> bool
    ensures unprivileged: !result || (!installed && !elevated)
    ensures read_only: !result || public_read || bounded_git
    ensures eligible: result == (!installed && !elevated && (public_read || bounded_git))
{
    return !installed && !elevated && (public_read || bounded_git);
}

// The absent default declaration is the empty interval at byte zero.
// A successful splice must remove a nonempty target, leave every other
// byte in order, and avoid overlap with a second declaration.
fn acl_span(size: i64, start: i64, end: i64, optional: bool) -> bool
    ensures bounded: !result || (0 <= start && start <= end && end <= size && size <= 1048576)
    ensures nonempty: !result || start < end || (optional && start == 0 && end == 0)
    ensures exact: result == (size <= 1048576 && start >= 0 && end <= size && (start < end || (optional && start == 0 && end == 0)))
{
    return size <= 1048576 && start >= 0 && end <= size && (start < end || (optional && start == 0 && end == 0));
}

fn acl_edit_order(start: i64, end: i64, a: i64, b: i64) -> i64
    ensures codes: result >= -1 && result <= 1
    ensures before: (result == 0) == (b <= start)
    ensures after: (result == 1) == (b > start && end <= a)
    ensures exact: (result >= 0) == (b <= start || end <= a)
{
    if b <= start { return 0; }
    if end <= a { return 1; }
    return -1;
}

fn acl_kept(size: i64, target: i64, other: i64) -> i64
    ensures interval: result == -1 || (result >= 0 && result < size && size <= 1048576)
    ensures length: result < 0 || result == size - target - other
    ensures exact: (result >= 0) == (size <= 1048576 && target > 0 && other >= 0 && target + other <= size)
{
    if size <= 0 || size > 1048576 || target <= 0 || target > size || other < 0 || other > size - target { return -1; }
    return size - target - other;
}

// Account catalog queries and native tool calls share the provider's batch
// count. A partial or unbound group cannot reach the execution loop.
fn native_batch(finished: bool, pending: bool, expected: i64, calls: i64, catalogs: i64, cancelled: bool) -> bool
    ensures terminal: !result || (finished && !cancelled)
    ensures bounded: !result || (calls >= 0 && catalogs >= 0 && calls + catalogs <= 64)
    ensures complete: !result || (expected == -1 || expected == calls + catalogs)
    ensures no_pending_text: !result || !pending || calls > 0
    ensures all_present: !(finished && !cancelled && calls > 0 && catalogs >= 0 && calls + catalogs <= 64 && expected == calls + catalogs) || result
{
    if !finished || cancelled || calls < 0 || calls > 64 || catalogs < 0 || catalogs > 64 - calls { return false; }
    return (!pending || calls > 0) && (expected == -1 || expected == calls + catalogs);
}

fn generation_usage(prompt: i64, tools: i64, output: i64, thought: i64, cached: i64, total: i64) -> bool
    ensures coherent: !result || (total == prompt + tools + output + thought && total <= 2147483647)
    ensures cached_subset: !result || (cached >= 0 && cached <= prompt)
    ensures nonnegative: !result || (prompt >= 0 && tools >= 0 && output >= 0 && thought >= 0)
    ensures complete: !(prompt >= cached && cached >= 0 && tools >= 0 && output >= 0 && thought >= 0 && total == prompt + tools + output + thought && total <= 2147483647) || result
{
    if total < 0 || total > 2147483647 || cached < 0 || prompt < cached || prompt > total { return false; }
    if tools < 0 || tools > total - prompt || output < 0 || output > total - prompt - tools { return false; }
    return thought == total - prompt - tools - output;
}

fn replay_native(same_provider: bool, same_model: bool, same_text: bool, parts: i64, ids: i64, calls: i64) -> bool
    ensures origin: !result || (same_provider && same_model)
    ensures projection: !result || (same_text && parts > 0 && ids == calls && calls >= 0)
    ensures exact: result == (same_provider && same_model && same_text && parts > 0 && ids == calls && calls >= 0)
{
    return same_provider && same_model && same_text && parts > 0 && ids == calls && calls >= 0;
}

// An imported browser account is a distinct, keyless, text-only capability.
// Locality is checked again at resolution and on the websocket endpoint.
fn browser_dispatch(imported: bool, local: bool, text_only: bool, credential_bytes: i64,
                    prompt: i64, live: bool, empty: bool) -> bool
    ensures authority: !result || (imported && local && text_only)
    ensures keyless: !result || credential_bytes == 0
    ensures fresh: !result || (live && empty)
    ensures bounded: !result || (prompt > 0 && prompt <= 1048576)
    ensures permitted: !(imported && local && text_only && credential_bytes == 0 && prompt > 0 && prompt <= 1048576 && live && empty) || result
{
    return imported && local && text_only && credential_bytes == 0 && prompt > 0 && prompt <= 1048576 && live && empty;
}

fn session_counter(prior: i64, added: i64) -> i64
    ensures capacity: result == -1 || (result >= 0 && result <= 1000000000000000)
    ensures additive: result < 0 || result == prior + added
    ensures monotone: result < 0 || (result >= prior && result >= added)
    ensures exact: (result >= 0) == (prior >= 0 && added >= 0 && prior + added <= 1000000000000000)
{
    if prior < 0 || prior > 1000000000000000 || added < 0 || added > 1000000000000000 - prior { return -1; }
    return prior + added;
}

// Only a browser explicitly selected in trusted host configuration may
// share the routine public-read path. Discovery, installation and proxies
// use the existing host approval path.
fn public_web(web: bool, browser: bool, selected: bool, automatic_download: bool, proxy: bool) -> bool
    ensures scope: !result || (web && !proxy)
    ensures host: !result || !browser || (selected && !automatic_download)
    ensures ordinary: browser || result == (web && !proxy)
    ensures exact: result == (web && !proxy && (!browser || (selected && !automatic_download)))
{
    return web && !proxy && (!browser || (selected && !automatic_download));
}

// Classify one present integer option before authorizing an external search.
fn search_number(integer: bool, n: i64, low: i64, high: i64) -> i64
    ensures invalid: (result == -2) == (!integer || low > high)
    ensures below: (result == -1) == (integer && low <= high && n < low)
    ensures above: (result == 1) == (integer && low <= high && n > high)
    ensures accepted: (result == 0) == (integer && low <= n && n <= high)
{
    if !integer || low > high { return -2; }
    if n < low { return -1; }
    if n > high { return 1; }
    return 0;
}

// A completed SSE response may still owe the HTTP chunk terminator.
// Waiting for it must not change the model result or extend a live request's budget.
fn stream_end_wait(chunked: bool, eof: bool, cancelled: bool, remaining: i64, bytes: i64) -> i64
    ensures bounded: result >= 0 && result <= 50
    ensures deadline: result == 0 || result <= remaining
    ensures eligible: (result > 0) == (chunked && !eof && !cancelled && remaining > 0 && bytes >= 0 && bytes < 67108864)
    ensures short: result == 0 || remaining > 50 || result == remaining
    ensures long: result == 0 || remaining <= 50 || result == 50
{
    if !chunked || eof || cancelled || remaining <= 0 || bytes < 0 || bytes >= 67108864 { return 0; }
    if remaining > 50 { return 50; }
    return remaining;
}

// A missing wire field retains its previous count. An explicit null clears
// the observation to -1. Negative wire numbers are rejected by the decoder.
fn cumulative_valid(previous: i64, next: i64) -> bool
    ensures bounded: !result || (next >= -1 && next <= 1000000000)
    ensures monotone: !result || next == -1 || next >= previous
    ensures exact: result == (next == -1 || (next >= 0 && next <= 1000000000 && next >= previous))
{
    return next == -1 || (next >= 0 && next <= 1000000000 && next >= previous);
}

// Only the Messages protocol reports input separately from both cache counters.
fn usage_total_inclusive(input: i64, hit: i64, written: i64) -> i64
    ensures bounded: result >= -1 && result <= 1000000000
    ensures valid: result < 0 || (input >= 0 && hit >= 0 && written >= 0 && hit + written <= result)
    ensures amount: result < 0 || result == input
    ensures complete: !(input >= 0 && input <= 1000000000 && hit >= 0 && written >= 0 && hit + written <= input) || result == input
{
    if input < 0 || input > 1000000000 || hit < 0 || hit > input || written < 0 || written > input - hit { return -1; }
    return input;
}

fn usage_total_separate(input: i64, hit: i64, written: i64) -> i64
    ensures bounded: result >= -1 && result <= 1000000000
    ensures valid: result < 0 || (input >= 0 && hit >= 0 && written >= 0 && hit + written <= result)
    ensures amount: result < 0 || result == input + hit + written
    ensures complete: !(input >= 0 && hit >= 0 && written >= 0 && input + hit + written <= 1000000000) || result == input + hit + written
{
    if input < 0 || input > 1000000000 || hit < 0 || hit > 1000000000 - input { return -1; }
    if written < 0 || written > 1000000000 - input - hit { return -1; }
    return input + hit + written;
}

// Only successful exploration waves consume the interactive synthesis budget.
// Plans, errors and duplicate reads do not supply new evidence.
const INACTIVE = 0;
const COLLECT = 1;
const SECOND = 2;
const CLASSIFY = 3;
const SYNTHESIZE = 4;
const FINALIZE = 5;

fn after_wave(stage: i64, observed: bool) -> i64
    ensures first: stage != 1 || !observed || result == 2
    ensures second: stage != 2 || !observed || result == 3
    ensures settle: stage != 4 || result == 5
    ensures stable: stage == 4 || (observed && (stage == 1 || stage == 2)) || result == stage
{
    if stage == SYNTHESIZE { return FINALIZE; }
    if observed && stage == COLLECT { return SECOND; }
    if observed && stage == SECOND { return CLASSIFY; }
    return stage;
}

fn admit_model_turn(finalizing: bool, has_tools: bool, cancelled: bool) -> bool
    ensures no_cancelled_turn: !cancelled || !result
    ensures text_only: !(finalizing && has_tools) || !result
    ensures preserve: cancelled || (finalizing && has_tools) || result
{
    return !cancelled && !(finalizing && has_tools);
}

// Subtask scope tree transition gate.
// Mode: 0 default, 1 plan (read-only), 2 auto-edit, 3 full-auto.
// Op: 0 open, 1 close, 2 next.
fn scope_transition_allowed(mode: i64, depth: i64, op: i64, has_unresolved_unsafe: bool) -> bool
    ensures plan_readonly: mode != 1 || !result
    ensures valid_inputs: !result || (mode >= 0 && mode <= 3 && mode != 1 && op >= 0 && op <= 2 && depth >= 0 && depth <= 8)
    ensures bounded_depth: op != 0 || !result || depth < 8
    ensures nonempty_close: (op != 1 && op != 2) || !result || depth > 0
    ensures no_fold_unsafe: (op != 1 && op != 2) || !has_unresolved_unsafe || !result
    ensures complete_open: !(mode >= 0 && mode <= 3 && mode != 1 && op == 0 && depth >= 0 && depth < 8) || result
    ensures complete_close: !(mode >= 0 && mode <= 3 && mode != 1 && (op == 1 || op == 2) && depth > 0 && depth <= 8 && !has_unresolved_unsafe) || result
{
    if mode < 0 || mode > 3 || mode == 1 { return false; }
    if depth < 0 || depth > 8 { return false; }
    if op == 0 { return depth < 8; }
    if op == 1 || op == 2 { return depth > 0 && !has_unresolved_unsafe; }
    return false;
}

// LIFO right-edge compilation may only mutate slots at or beyond the active edge.
fn scope_prefix_safe(active_edge: i64, mutated_offset: i64) -> bool
    ensures exact: result == (active_edge >= 0 && mutated_offset >= active_edge)
{
    return active_edge >= 0 && mutated_offset >= active_edge;
}

// Classify one active scope node's context pressure against the context window.
// Tiers: 0 normal (< 25%), 1 advise (25%..50%), 2 high (>= 50%).
fn scope_pressure_tier(node_tokens: i64, window_tokens: i64) -> i64
    ensures bounded: result >= 0 && result <= 2
    ensures invalid_zero: !(node_tokens <= 0 || window_tokens <= 0 || node_tokens > 1000000000 || window_tokens > 1000000000) || result == 0
    ensures tier_zero: (result == 0) == (node_tokens <= 0 || window_tokens <= 0 || node_tokens > 1000000000 || window_tokens > 1000000000 || node_tokens * 4 < window_tokens)
    ensures tier_one: (result == 1) == (node_tokens > 0 && window_tokens > 0 && node_tokens <= 1000000000 && window_tokens <= 1000000000 && node_tokens * 4 >= window_tokens && node_tokens * 2 < window_tokens)
    ensures tier_two: (result == 2) == (node_tokens > 0 && window_tokens > 0 && node_tokens <= 1000000000 && window_tokens <= 1000000000 && node_tokens * 2 >= window_tokens)
{
    if node_tokens <= 0 || window_tokens <= 0 || node_tokens > 1000000000 || window_tokens > 1000000000 { return 0; }
    if node_tokens * 2 >= window_tokens { return 2; }
    if node_tokens * 4 >= window_tokens { return 1; }
    return 0;
}

// A socket handle can be reused while a worker is still computing a reply.
fn agent_recipient(ready: bool, owner: i64, active: i64) -> bool
    ensures active_connection: !result || (ready && active > 0)
    ensures same_connection: !result || owner == active
    ensures deliver: !ready || owner <= 0 || owner != active || result
{
    return ready && owner > 0 && owner == active;
}

// An explicit bearer credential takes precedence over a URL credential.
fn agent_credential(bearer: bool, header_matches: bool, query: bool, query_matches: bool) -> bool
    ensures explicit: !bearer || result == header_matches
    ensures fallback: bearer || result == (query && query_matches)
    ensures required: !result || bearer || query
{
    if bearer { return header_matches; }
    return query && query_matches;
}

// Control frames are handled separately and leave the partial message intact.
// For a data frame return its original kind, or -1 for an invalid transition.
fn agent_fragment(open: i64, opcode: i64) -> i64
    ensures fresh: open != 0 || (opcode != 1 && opcode != 2) || result == opcode
    ensures continuation: opcode != 0 || (open != 1 && open != 2) || result == open
    ensures range: result == -1 || result == 1 || result == 2
    ensures valid: result == -1 || ((open == 0 && opcode == result) || (open == result && opcode == 0))
{
    if open == 0 && (opcode == 1 || opcode == 2) { return opcode; }
    if opcode == 0 && (open == 1 || open == 2) { return open; }
    return -1;
}
