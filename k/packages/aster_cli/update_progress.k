// One stderr meter per update invocation. Redraws reserve the last column.
namespace updatebar;
import std;
import os;
import time;

struct Meter {
    interactive: bool = false,
    open: bool = false,
    start: i64 = 0,
    last: i64 = 0,
}

var meter = Meter { .. };

fn begin() {
    var term: u8[>..] = [];
    meter = Meter { interactive: is_tty(2) && (!env("TERM", term) || term[..] != "dumb"), .. };
    show("Checking for updates...");
}

fn width() -> i64 {
    let cols = tty_cols(2);
    return if cols > 0 { (cols as i64) - 1 } else { 79 };
}

fn show(text: const u8[:]) {
    if !meter.interactive { write_stderr(str(text, "\n")); return; }
    write_stderr(str("\r\x1b[2K", text[..min(width(), text.len)]));
    meter.open = true;
}

fn finish() {
    if meter.open { write_stderr("\r\x1b[2K"); meter.open = false; }
}

fn fail(message: const u8[:]) -> i32 {
    finish();
    write_stderr(str("Error: ", message, "\n"));
    return 1;
}

fn download(got: i64, total: i64, elapsed: i64, columns: i64) -> u8[>..] {
    let received = (got as f64) / 1048576.0;
    let speed = received / (max(elapsed, 1000000) / 1000000000.0);
    var size: u8[>..] = [];
    format_flt(size, received, 1);
    var result = str("Downloading ");
    if total < 0 {
        format(result, size[..], " MiB  ");
        format_flt(result, speed, 1);
        result.append(" MiB/s");
    } else {
        size.push('/');
        format_flt(size, total / 1048576.0, 1);
        size.append(" MiB");
        let fraction = (min(got, total) as f64) / max(total, 1);
        var suffix: u8[>..] = [];
        format_int(suffix, (fraction * 100.0) as! i64, 10, 3, ' ');
        suffix.push('%');
        let brief = suffix.len;
        format(suffix, "  ", size[..]);
        let compact = suffix.len;
        suffix.append("  ");
        format_flt(suffix, speed, 1);
        suffix.append(" MiB/s");
        let bar = min(28, columns - result.len - 1 - suffix.len);
        if bar >= 8 {
            let inner = bar - 2;
            let filled = (fraction * inner) as! i64;
            result.push('[');
            for i in inner { result.push(if i < filled { '=' } else if i == filled { '>' } else { ' ' }); }
            format(result, "] ", suffix[..]);
        } else if result.len + compact <= columns { result.append(suffix[..compact]); }
        else { result.append(suffix[..brief]); }
    }
    if result.len > columns { result.resize(columns, 0); }
    return result;
}

fn push(got: i64, total: i64) {
    if !meter.interactive { return; }
    let now = time::monotonic_ns();
    if got == 0 { meter.start = now; }
    else if got != total && now - meter.last < 100000000 { return; }
    show(download(got, total, now - meter.start, width()));
    meter.last = time::monotonic_ns();
}
