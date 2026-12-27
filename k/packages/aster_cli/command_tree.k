namespace grammar;
import std;
import .command_data;

// Metadata is in clap declaration order. Direct children occupy disjoint
// subtrees, so the next sibling is always at the current child's end.
fn children<F>(cmd: Command) {
    var index = cmd.index + 1;
    while index < cmd.next {
        let child = COMMANDS[index];
        F(child);
        index = child.next;
    }
}

fn matches(names: const u8[:], token: const u8[:]) -> bool {
    if token.len == 0 || names.len == 0 { return false; }
    for name in split(names, ' ') { if token == name { return true; } }
    return false;
}

fn child_index(cmd: Command, token: const u8[:]) -> i64 {
    children(cmd) { child =>
        if child.name == token || matches(child.aliases, token) || matches(child.alternate, token) {
            return child.index;
        }
    }
    return -1;
}

fn option(index: i64) -> Argument {
    return ARGUMENTS[INDEX[index]];
}

// Suggestions are diagnostic only. Dispatch always needs an exact spelling.
fn similarity(input: const u8[:], name: const u8[:]) -> f64 {
    if name.len > 64 || input.len == 0 || input.len > name.len * 10 { return 0.0; }
    let window = max(0, max(input.len, name.len) / 2 - 1);
    var used: bool[64] = [false; 64];
    var matched: u8[..64] = "";
    for c, i in input {
        for j in max(0, i - window)..min(name.len, i + window + 1) {
            if !used[j] && c == name[j] {
                used[j] = true;
                matched.push(c);
                break;
            }
        }
    }
    if matched.len == 0 { return 0.0; }
    var count = 0;
    var different = 0;
    for c, j in name {
        if used[j] {
            if matched[count] != c { different++; }
            count++;
        }
    }
    let n = count as f64;
    return (n / input.len + n / name.len + (n - (different / 2)) / n) / 3.0;
}
