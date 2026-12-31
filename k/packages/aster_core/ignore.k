namespace retrieval;
import std;
import path;

fn ignored(rules: const u8[:], file: const u8[:], name: const u8[:]) -> bool {
    var skip = false;
    each_split(rules, '\n') { raw =>
        var line = trim(raw);
        if line.len > 0 && line[0] != '#' {
            let negate = line[0] == '!';
            if negate { line = line[1..]; }
            let rooted = line.len > 0 && line[0] == '/';
            if rooted { line = line[1..]; }
            if ends_with(line, "/") { line = line[..line.len - 1]; }
            if line.len > 0 && (path::match_glob(line, file) || (!rooted && path::match_glob(line, name))) { skip = !negate; }
        }
    }
    return skip;
}

struct Directory {
    offset: i64,
    length: i64,
    depth: i64,
    parent: i64,
    ignore_at: i64 = 0,
    ignore_len: i64 = 0,
}

struct Source {
    offset: i64,
    length: i64,
    size: i64,
    modified: i64,
    nanos: u64,
    version: u64[6],
    versioned: bool,
    reuse: bool = false,
    skipped: bool = false,
}

root struct Scanner {
    sources: Source[>..],
    total: i64 = 0,
    paths: u8[>..],
    rules: u8[>..],
    dirs: Directory[>..],
    wiki_only: bool = false,
}
