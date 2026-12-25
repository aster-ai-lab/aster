// Retry-After is the only response metadata search workers export. Use a
// relative delay so changes to wall time cannot move an open circuit deadline.
namespace web;
import std;
import time;
import .download_path;

fn retry_date(value: const u8[:]) -> i64 {
    var year: i64 = 0;
    var day: i64 = 0;
    var month: u8[..3] = "";
    var weekday: u8[..9] = "";
    var clock: u8[..8] = "";
    if value.len == 29 && value[3..5] == ", " && value[7] == ' ' && value[11] == ' ' &&
       value[16] == ' ' && value[25..] == " GMT" {
        if !time::parse_digits(value, 5, 2, day) || !time::parse_digits(value, 12, 4, year) { return -1; }
        weekday.append(value[..3]);
        month.append(value[8..11]);
        clock.append(value[17..25]);
    } else if value.len == 24 && value[3] == ' ' && value[7] == ' ' && value[10] == ' ' && value[19] == ' ' {
        let offset = if value[8] == ' ' { 9 } else { 8 };
        if !time::parse_digits(value, offset, 10 - offset, day) || !time::parse_digits(value, 20, 4, year) { return -1; }
        weekday.append(value[..3]);
        month.append(value[4..7]);
        clock.append(value[11..19]);
    } else {
        let name, tail, found = split_once(value, ',');
        if !found || name.len < 6 || name.len > 9 || tail.len != 23 || tail[0] != ' ' ||
           tail[3] != '-' || tail[7] != '-' || tail[10] != ' ' || tail[19..] != " GMT" { return -1; }
        if !time::parse_digits(tail, 1, 2, day) || !time::parse_digits(tail, 8, 2, year) { return -1; }
        year += if year < 70 { 2000 } else { 1900 };
        weekday.append(name);
        month.append(tail[4..7]);
        clock.append(tail[11..19]);
    }
    let idx = find("JanFebMarAprMayJunJulAugSepOctNovDec", month[..]);
    if idx < 0 || idx % 3 != 0 || year < 1970 || day < 1 || day > time::days_in_month(year as i32, (idx / 3 + 1) as u8) { return -1; }
    var h: i64 = 0;
    var m: i64 = 0;
    var s: i64 = 0;
    if clock[2] != ':' || clock[5] != ':' || !time::parse_digits(clock, 0, 2, h) ||
       !time::parse_digits(clock, 3, 2, m) || !time::parse_digits(clock, 6, 2, s) ||
       h > 23 || m > 59 || s > 59 { return -1; }
    let seconds = time::utc_to_unix(time::UtcDateTime { year: year as i32, month: (idx / 3 + 1) as u8,
        day: day as u8, hour: h as u8, minute: m as u8, second: s as u8, .. });
    let position = (seconds / 86400 + 4) % 7;
    var i = 0;
    for label in split("Sunday Monday Tuesday Wednesday Thursday Friday Saturday", ' ') {
        if i == position && (label == weekday[..] || label[..3] == weekday[..]) { return seconds; }
        i++;
    }
    return -1;
}

fn retry_delay(headers: const u8[:], now_ms: i64) -> i64 {
    let value = download::header(headers, "retry-after");
    let seconds, valid = parse_int_bits(value, false);
    if valid { return if seconds >= 86400 { 86400000 } else { (seconds as i64) * 1000 }; }
    let date = retry_date(value);
    if date < 0 || now_ms < 0 { return -1; }
    let millis = max(0, date * 1000 - now_ms);
    return min(86400000, ((millis + 999) / 1000) * 1000);
}
