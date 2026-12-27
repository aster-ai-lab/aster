// Compatibility with WorktreeDb schema 1. All filter values are bound,
// never interpolated. Listing opens an existing database read-only.
namespace registry;
import std;
import os;
import json;
import text.unicode;
import aster_os;
import aster_sqlite;
import .value;
import .config;
import .store;
import .permission_rules;

const INVALID = -32602;
const FAILED = -32603;
const MAX_BODY = 16777216;
const COLUMNS = "id,path,source_repo,repo_name,kind,creation_mode,git_ref,head_commit,session_id,creator_pid,created_at,last_accessed_at,status,metadata";

fn valid_kind(kind: const u8[:]) -> bool {
    return kind == "manual" || kind == "ab" || kind == "pool" || kind == "session" || kind == "fork" || kind == "subagent";
}

fn shared(home: const u8[:]) -> bool {
    var raw: u8[>..] = [];
    if env("GROK_SQLITE_JOURNAL_MODE", raw) {
        let mode = permissions::lowercase(trim(raw[..]));
        if mode[..] == "wal" { return false; }
        if mode[..] == "truncate" { return true; }
    }
    return volume::network(home);
}

fn hostname_tag(name: const u8[:]) -> u8[>..] {
    var part: u8[>..] = [];
    let lower = permissions::lowercase(trim(name));
    each_utf8(lower[..]) { c =>
        if part.len < 24 { part.push(if c < 128 && ascii::is_alnum(c as! u8) { c as! u8 } else { '-' }); }
    }
    var start = 0;
    var end = part.len;
    while start < end && part[start] == '-' { start++; }
    while start < end && part[end - 1] == '-' { end--; }
    return str(part[start..end]);
}

fn path(home: const u8[:], network: bool) -> u8[>..] {
    var host: u8[>..] = [];
    if network && hostname(host) {
        let tag = hostname_tag(host);
        if tag.len > 0 { return config::join_path(home, str("worktrees.h-", tag[..], ".db")); }
    }
    return config::join_path(home, "worktrees.db");
}

fn truncate_journal(db: u64) -> bool {
    return sqlite::execute(db, "PRAGMA locking_mode=EXCLUSIVE") &&
        sqlite::execute(db, "PRAGMA journal_mode=TRUNCATE") &&
        sqlite::execute(db, "PRAGMA locking_mode=NORMAL");
}

fn initialize(db: u64, network: bool) -> bool {
    if network {
        if !truncate_journal(db) { return false; }
    } else if !sqlite::execute(db, "PRAGMA journal_mode=WAL") { return false; }
    if !sqlite::execute(db, "BEGIN IMMEDIATE") { return false; }
    let table = """
CREATE TABLE IF NOT EXISTS worktrees (
    id TEXT PRIMARY KEY, path TEXT UNIQUE NOT NULL, source_repo TEXT NOT NULL,
    repo_name TEXT NOT NULL, kind TEXT NOT NULL DEFAULT 'session',
    creation_mode TEXT NOT NULL DEFAULT 'linked', git_ref TEXT, head_commit TEXT,
    session_id TEXT, creator_pid INTEGER, created_at INTEGER NOT NULL,
    last_accessed_at INTEGER, status TEXT NOT NULL DEFAULT 'alive', metadata TEXT
)
""";
    for command in ["CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)", table,
        "CREATE INDEX IF NOT EXISTS idx_worktrees_repo ON worktrees(repo_name)",
        "CREATE INDEX IF NOT EXISTS idx_worktrees_status_kind ON worktrees(status,kind)",
        "CREATE INDEX IF NOT EXISTS idx_worktrees_session ON worktrees(session_id)",
        "CREATE INDEX IF NOT EXISTS idx_worktrees_created ON worktrees(created_at)",
        "INSERT OR IGNORE INTO meta(key,value) VALUES('schema_version','1')",
        "UPDATE meta SET value='1' WHERE key='schema_version' AND CAST(value AS INTEGER)<1", "COMMIT"] {
        if !sqlite::execute(db, command) { sqlite::execute(db, "ROLLBACK"); return false; }
    }
    return true;
}

fn optional_text(node: json::Node?) -> bool {
    guard node else { return true; }
    match node.val {
        Null => { return true; },
        Str => { return true; },
        _ => { return false; },
    }
}

fn age_cursor(db: u64) -> u8[>..] {
    var name: u8[>..] = [];
    let statement = sqlite::prepare(db, "SELECT value FROM meta WHERE key='last_age_cursor'");
    if statement == 0 { return name; }
    defer sqlite::finalize(statement);
    if sqlite::step(statement) == sqlite::ROW { sqlite::text(statement, 0, name); }
    return name;
}

fn save_cursor(db: u64, name: const u8[:]) -> bool {
    let statement = sqlite::prepare(db, "INSERT OR REPLACE INTO meta(key,value) VALUES('last_age_cursor',?1)");
    if statement == 0 { return false; }
    defer sqlite::finalize(statement);
    return sqlite::bind(statement, 1, name) && sqlite::step(statement) == sqlite::DONE;
}

fn optional_flag(node: json::Node?) -> bool {
    guard node else { return true; }
    let _, ok = json::as_bool(node);
    return ok;
}

fn column(statement: u64, index: i32, out: u8[>..]&) -> bool {
    let kind = sqlite::kind(statement, index);
    if kind == sqlite::NIL {
        if index < 6 || index == 10 || index == 12 { return false; }
        out.append("null");
        return true;
    }
    if index >= 9 && index <= 11 {
        if kind != sqlite::INTEGER { return false; }
        let n = sqlite::integer(statement, index);
        json::format_int(out, if index == 9 { n & 4294967295 } else { n });
        return true;
    }
    var text: u8[>..] = [];
    if !sqlite::text(statement, index, text) || !unicode::valid_utf8(text) { return false; }
    if index == 13 {
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let metadata, err = json::parse(text, nodes, decoded);
        if err.len != 0 { out.append("null"); }
        else { value::write(out, metadata); }
    } else if index == 4 && !valid_kind(text) { out.append("\"manual\""); }
    else if index == 12 && text[..] != "alive" { out.append("\"dead\""); }
    else { json::format_string(out, text); }
    return true;
}

fn rows(db: u64, include_all: bool, kind: const u8[:], repo: json::Node?, out: u8[>..]&, oldest: bool = false) -> bool {
    let order = if oldest { "MAX(COALESCE(last_accessed_at,created_at),created_at),created_at DESC" } else { "created_at DESC" };
    let sql = str("SELECT ", COLUMNS, " FROM worktrees WHERE (?1 OR status='alive') AND (?2 IS NULL OR kind=?2) AND (?3 IS NULL OR repo_name=?3) ORDER BY ", order);
    let stmt = sqlite::prepare(db, sql);
    if stmt == 0 { return false; }
    defer sqlite::finalize(stmt);
    let name, filter_repo = json::as_string(repo);
    if sqlite::bind_i64(stmt, 1, if include_all { 1 } else { 0 }) != 0 ||
        (kind.len > 0 && !sqlite::bind(stmt, 2, kind)) || (filter_repo && !sqlite::bind(stmt, 3, name)) { return false; }
    out.push('[');
    var count = 0;
    loop {
        let result = sqlite::step(stmt);
        if result == sqlite::DONE { break; }
        if result != sqlite::ROW || count >= 50000 { return false; }
        if count > 0 { out.push(','); }
        out.push('{');
        var index: i32 = 0;
        for field in split(COLUMNS, ',') {
            if index > 0 { out.push(','); }
            json::format_key(out, field);
            if !column(stmt, index, out) || out.len > MAX_BODY { return false; }
            index++;
        }
        out.push('}');
        count++;
    }
    out.push(']');
    return true;
}

fn list(params: json::Node?, out: u8[>..]&) -> i64 {
    let repo = json::member(params, "repo");
    let kinds = json::member(params, "type");
    if !value::fields(params, " repo type includeAll ") || !optional_text(repo) ||
        !optional_flag(json::member(params, "includeAll")) || (kinds && !value::is_array(kinds)) { return INVALID; }
    var filter: u8[>..] = [];
    if kinds {
        json::each(kinds) { item =>
            if filter.len != 0 { out.append("the current registry accepts at most one worktree type filter"); return INVALID; }
            let literal, ok = json::as_string(item);
            if !ok { return INVALID; }
            filter.append(permissions::lowercase(trim(literal)));
            if !valid_kind(filter) { format(out, "unknown worktree type: ", literal); return INVALID; }
        }
    }
    return read_rows(value::flag(params, "includeAll"), filter, repo, out);
}

fn read_rows(include_all: bool, filter: const u8[:], repo: json::Node?, out: u8[>..]&) -> i64 {
    let home = store::product_home();
    let network = shared(home);
    let file = path(home, network);
    if stat_kind(file, false) == 0 { out.append("[]"); return 0; }
    if stat_kind(file, false) != 1 { return FAILED; }
    if !network {
        let reader = sqlite::connect(file, false);
        if reader == 0 { return FAILED; }
        defer sqlite::close_v2(reader);
        if rows(reader, include_all, filter, repo, out) { return 0; }
        // The Darwin SQLite VFS can return CANTOPEN on the first read
        // after a peer checkpoints WAL and unlinks the -shm and -wal files.
        // Retry only that case with normal locks and SQL writes disabled.
        if sqlite::error_code(reader) != 14 || out.len != 0 { return FAILED; }
    }
    let db = sqlite::connect(file, true, false);
    if db == 0 { return FAILED; }
    defer sqlite::close_v2(db);
    if (network && !truncate_journal(db)) || !sqlite::execute(db, "PRAGMA query_only=ON") { return FAILED; }
    if !rows(db, include_all, filter, repo, out) { return FAILED; }
    return 0;
}
