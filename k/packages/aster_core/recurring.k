// Interactive, session-scoped schedules. All deadlines are monotonic milliseconds.
namespace recurring;
import std;
import .commands;

const WEEK = 604800;
const LIMIT = 50;

struct Job {
    owner: i64,
    number: i64,
    model: i64,
    effort: u8[..16] = "",
    period: i64,
    next: i64,
    expires: i64,
    child: u8[..128] = "",
    prompt: u8[..4096] = "",
}

fn unit(word: const u8[:]) -> i64 {
    if word == "s" || word == "second" || word == "seconds" { return 1; }
    if word == "m" || word == "minute" || word == "minutes" { return 60; }
    if word == "h" || word == "hour" || word == "hours" { return 3600; }
    if word == "d" || word == "day" || word == "days" { return 86400; }
    return 0;
}

fn interval(text: const u8[:], every: bool) -> i64, const u8[:] {
    let token, rest = commands::parts(text);
    var count = 0;
    var digits = 0;
    for c in token {
        if !ascii::is_digit(c) { break; }
        count = count * 10 + (c - '0');
        if count > WEEK { return -1, ""; }
        digits++;
    }
    if digits == 0 {
        let single = unit(token);
        if every && single > 0 { return max(60, single), rest; }
        return if every { -1 } else { 0 }, "";
    }
    let word, after = commands::parts(rest);
    let scale = unit(if digits == token.len { word } else { token[digits..] });
    if scale == 0 || count == 0 || count * scale > WEEK { return -1, ""; }
    return max(60, count * scale), if digits == token.len { after } else { rest };
}

// Zero asks for the missing interval. An invalid or incomplete request is -1.
fn parse(input: const u8[:]) -> i64, const u8[:] {
    let text = trim(input);
    if text.len == 0 || text.len > 4096 { return -1, ""; }
    for c in text { if c < 32 || c == 127 { return -1, ""; } }
    let first, rest = commands::parts(text);
    let cut = rfind(text, " every ");
    if cut > 0 {
        let period, tail = interval(text[cut+7..], true);
        if period <= 0 || tail.len != 0 { return -1, ""; }
        return period, trim(text[..cut]);
    }
    let explicit = first == "every";
    let seconds, body = interval(if explicit { rest } else { text }, explicit);
    if seconds == 0 { return 0, text; }
    if seconds < 0 || body.len == 0 { return -1, ""; }
    return seconds, body;
}

fn due(job: Job&, now: i64) -> bool {
    if now < job.next || now >= job.expires { return false; }
    // Missed intervals are coalesced. A slow child never overlaps its successor.
    job.next += ((now - job.next) / job.period + 1) * job.period;
    return job.child.len == 0;
}

fn count(jobs: const Job[:], owner: i64) -> i64 {
    var total = 0;
    for job in jobs { if job.owner == owner { total++; } }
    return total;
}

fn erase(jobs: Job[>..]&, index: i64) {
    if index + 1 < jobs.len { jobs[index] = jobs[jobs.len-1]; }
    jobs.pop();
}
