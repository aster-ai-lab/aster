// Ownership follows the SQLite C API. A worker owns a connection and each
// statement for its entire lifetime. Copy every column before the next step.
namespace sqlite;
import std;
import ffi;

// Native builds load the host SQLite. The static cross build changes
// just these declarations and links the pinned upstream amalgamation.
extern "sqlite3" {
    fn open_v2(path: const u8&, connection: u64&, flags: i32, vfs: u64) -> i32 = "sqlite3_open_v2";
    fn close_v2(connection: u64) -> i32 = "sqlite3_close_v2";
    fn busy_timeout(connection: u64, ms: i32) -> i32 = "sqlite3_busy_timeout";
    fn limit_resource(connection: u64, kind: i32, size: i32) -> i32 = "sqlite3_limit";
    fn prepare_v2(connection: u64, sql: const u8&, size: i32, statement: u64&, tail: u64) -> i32 = "sqlite3_prepare_v2";
    fn finalize(statement: u64) -> i32 = "sqlite3_finalize";
    fn bind_text(statement: u64, index: i32, data: const u8&, size: i32, destroy: u64) -> i32 = "sqlite3_bind_text";
    fn bind_i64(statement: u64, index: i32, number: i64) -> i32 = "sqlite3_bind_int64";
    fn step(statement: u64) -> i32 = "sqlite3_step";
    fn kind(statement: u64, column: i32) -> i32 = "sqlite3_column_type";
    fn as_pointer(statement: u64, column: i32) -> u64 = "sqlite3_column_text";
    fn size(statement: u64, column: i32) -> i32 = "sqlite3_column_bytes";
    fn integer(statement: u64, column: i32) -> i64 = "sqlite3_column_int64";
    fn changes(connection: u64) -> i32 = "sqlite3_changes";
    fn error_code(connection: u64) -> i32 = "sqlite3_errcode";
    fn error_message_ptr(connection: u64) -> u64 = "sqlite3_errmsg";
}

// SQLite owns this buffer until the next operation on the connection.
fn error_message(connection: u64) -> u8[>..] {
    return ffi::cstr(error_message_ptr(connection));
}

const ROW: i32 = 100;
const DONE: i32 = 101;
const INTEGER: i32 = 1;
const TEXT: i32 = 3;
const NIL: i32 = 5;
const LIMIT: i32 = 8388608;

fn prepare(db: u64, sql: const u8[:]) -> u64 {
    if db == 0 || sql.len == 0 || sql.len > 1048576 || contains(sql, 0) { return 0; }
    var statement: u64 = 0;
    if prepare_v2(db, sql[0], sql.len as! i32, statement, 0) != 0 { return 0; }
    return statement;
}

// SQL is always application-owned. Pass values only through bound parameters.
fn execute(db: u64, sql: const u8[:]) -> bool {
    let stmt = prepare(db, sql);
    if stmt == 0 { return false; }
    defer finalize(stmt);
    var result = step(stmt);
    while result == ROW { result = step(stmt); }
    return result == DONE;
}

fn connect(path: const u8[:], writable: bool, create: bool = false) -> u64 {
    if path.len == 0 || contains(path, 0) { return 0; }
    let name = str(path, "\0");
    var db: u64 = 0;
    // NOFOLLOW. Only an explicit writable create may make a new file.
    let flags: i32 = if !writable { 0x01000001 } else if create { 0x01000006 } else { 0x01000002 };
    if open_v2(name[0], db, flags, 0) != 0 {
        if db != 0 { close_v2(db); }
        return 0;
    }
    limit_resource(db, 0, LIMIT);
    limit_resource(db, 7, 0);
    if busy_timeout(db, 5000) != 0 || !execute(db, "PRAGMA trusted_schema=OFF") {
        close_v2(db);
        return 0;
    }
    return db;
}

fn bind(stmt: u64, index: i32, value: const u8[:]) -> bool {
    if stmt == 0 || index <= 0 || value.len > LIMIT { return false; }
    // SQLITE_TRANSIENT. Include an address even for a non-null empty string.
    let bytes = str(value, "\0");
    return bind_text(stmt, index, bytes[0], value.len as! i32, (-1) as! u64) == 0;
}

fn text(stmt: u64, column: i32, out: u8[>..]&) -> bool {
    if stmt == 0 || column < 0 || kind(stmt, column) != TEXT { return false; }
    let ptr = as_pointer(stmt, column);
    let count = size(stmt, column);
    return count >= 0 && count <= LIMIT && ffi::bytes(ptr, count, out);
}
