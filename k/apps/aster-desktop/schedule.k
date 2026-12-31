// Desktop task deadlines use wall-clock milliseconds. Cron fields use local civil time.
namespace desktopschedule;

import std;
import time;
import json;
import aster_core.value;

fn decimal(s: const u8[:]) -> i64 {
    if s.len == 0 || s.len > 6 { return -1; }
    for c in s { if c < '0' || c > '9' { return -1; } }
    let n, ok = parse_int(s);
    return if ok { n } else { -1 };
}

fn mask(field: const u8[:], low: i64, high: i64) -> i64 {
    var bits: i64 = 0;
    if field.len == 0 || field[field.len-1] == ',' { return 0; }
    for part in split(field, ',') {
        let span, step, stepped = split_once(part, '/');
        let stride = if stepped { decimal(step) } else { 1 };
        if stride < 1 || stride > high - low + 1 { return 0; }
        let start, end, range = split_once(span, '-');
        let first = if span == "*" { low } else { decimal(start) };
        let last = if range { decimal(end) } else if stepped || span == "*" { high } else { first };
        if first < low || last < first || last > high { return 0; }
        var v = first;
        while v <= last {
            bits = bits | (1 << v);
            v += stride;
        }
    }
    return bits;
}

fn local_offset() -> i64 {
    let before = time::now_unix();
    let local, ok = time::local_datetime();
    if !ok { return 0; }
    let seconds = time::utc_to_unix(local) - before;
    return ((seconds + (if seconds < 0 { -30 } else { 30 })) / 60) * 60;
}

fn cron(rule: const u8[:], at: i64, offset: i64) -> i64 {
    let lows = [0, 0, 1, 1, 0];
    let highs = [59, 23, 31, 12, 7];
    var fields: i64[5] = [0; 5];
    var index = 0;
    for part in split(rule, ' ') {
        if part.len == 0 { continue; }
        if index >= 5 { return -1; }
        fields[index] = mask(part, lows[index], highs[index]);
        if fields[index] == 0 { return -1; }
        index++;
    }
    if index != 5 { return -1; }
    if (fields[4] & 128) != 0 { fields[4] = fields[4] | 1; }
    let local = at / 1000 + offset;
    let midnight = local - local % 86400;
    // Leap day constrained to one weekday may recur only after 28 years.
    for day in 14610 {
        let base = midnight + day * 86400;
        let date = time::unix_to_utc(base);
        if (fields[2] & (1 << date.day)) == 0 || (fields[3] & (1 << date.month)) == 0 ||
            (fields[4] & (1 << date.weekday)) == 0 { continue; }
        for hour in 24 {
            if (fields[1] & (1 << hour)) == 0 { continue; }
            for minute in 60 {
                let next = base + hour * 3600 + minute * 60;
                if next > local && (fields[0] & (1 << minute)) != 0 { return (next - offset) * 1000; }
            }
        }
    }
    return -1;
}

// Zero denotes a completed one-shot. Negative values reject an invalid schedule.
fn deadline(task: json::Node?, at: i64, saving: bool, offset: i64) -> i64 {
    let repeat = value::text(task, "repeat");
    let rule = value::text(task, "expression");
    let due = value::number(task, "nextRun");
    if rule.len > 128 { return -1; }
    var interval: i64 = 0;
    if rule.len == 0 {
        if due <= 0 || due >= 253402300800000 || (saving && due <= at) { return -1; }
        if saving && (repeat == "once" || repeat == "hourly" || repeat == "daily" || repeat == "weekly") { return due; }
        if repeat == "once" { return 0; }
        if repeat == "hourly" { interval = 3600000; }
        else if repeat == "daily" { interval = 86400000; }
        else if repeat == "weekly" { interval = 604800000; }
        else { return -1; }
    } else if repeat == "interval" {
        let minutes = decimal(rule);
        if minutes < 1 || minutes > 525600 { return -1; }
        interval = minutes * 60000;
        if saving { return at + interval; }
    } else if repeat == "cron" || repeat == "hourly" || repeat == "daily" || repeat == "weekly" ||
              repeat == "weekdays" || repeat == "customDays" {
        return cron(rule, at, offset);
    } else { return -1; }
    return due + ((at - due) / interval + 1) * interval;
}
