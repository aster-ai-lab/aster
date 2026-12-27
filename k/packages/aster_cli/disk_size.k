namespace diskusage;
import std;

fn add(bytes: i64, extra: i64) -> i64 {
    return bytes + min(9223372036854775807 - bytes, max(0, extra));
}

fn size_text(n: i64) -> u8[>..] {
    if n < 0 { return str("-"); }
    if n < 1024 { return str(n, " B"); }
    var divisor = 1024;
    for unit in ["KB", "MB", "GB", "TB", "PB", "EB"] {
        if n / divisor < 1024 || unit == "EB" {
            let part = (n % divisor) as! u64;
            let rounded = ((part * 10) / (divisor as! u64)) as! i64;
            let rest = ((part * 10) % (divisor as! u64)) as! i64;
            let up = rest * 2 > divisor || (rest * 2 == divisor && rounded % 2 != 0);
            let units = (n / divisor) * 10 + rounded + (if up { 1 } else { 0 });
            if units < 10240 || unit == "EB" { return str(units / 10, ".", units % 10, " ", unit); }
        }
        divisor *= 1024;
    }
    return str(n, " B");
}

fn size_cell(out: u8[>..]&, bytes: i64) {
    let text = size_text(bytes);
    for _ in max(2, 12-text.len) { out.push(' '); }
    format(out, text[..], "  ");
}
