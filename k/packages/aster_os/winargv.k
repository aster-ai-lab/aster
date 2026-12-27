// Testable without kernel32. cmd.exe /S /C strips a single pair of outer
// quotes and interprets the rest as written. Native programs use CRT argv.
namespace winargv;
import std;
import text.unicode;

const SHELL = "cmd.exe\0/d\0/s\0/c\0";

fn line(raw: const u8[:], shell: bool, count: i64 = -1) -> u8[>..] {
    if raw.len < 3 || !ends_with(raw, "\0\0") || !unicode::valid_utf8(raw) { return str(""); }
    if shell {
        if !starts_with(raw, SHELL) || raw.len <= SHELL.len + 2 { return str(""); }
        let command = raw[SHELL.len..raw.len - 2];
        if contains(command, 0) { return str(""); }
        return str("cmd.exe /d /s /c \"", command, "\"");
    }
    if raw[0] == 0 { return str(""); }
    var text: u8[>..] = [];
    var offset = 0;
    var seen = 0;
    for byte, i in raw[..raw.len-1] {
        if byte != 0 { continue; }
        let arg = raw[offset..i];
        if arg.len == 0 && count < 0 { return str(""); }
        offset = i + 1;
        seen++;
        if text.len > 0 { text.push(' '); }
        text.push('"');
        var slashes = 0;
        for c in arg {
            if c == '\\' { slashes++; continue; }
            for _ in (if c == '"' { slashes * 2 + 1 } else { slashes }) { text.push('\\'); }
            text.push(c);
            slashes = 0;
        }
        for _ in slashes * 2 { text.push('\\'); }
        text.push('"');
    }
    if count >= 0 && seen != count { return str(""); }
    return text;
}
