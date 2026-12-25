namespace moli;
import std;
import os;
import path;
import json;
import crypto;
import time;
import sync;
import archive.tar;
import archive.zip;
import compress.gzip;
import aster_core.config;
import aster_core.store;
import aster_office;
import aster_json;
import aster_os;
import .manifest;
import .locations;

const MAX_ARCHIVE = 134217728;
const MAX_BINARY = 268435456;
const RECEIPT = "aster/moli-runtime-receipt/v1";

fn digest(data: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    crypto::sha256_hex(data, out);
    return out;
}

fn extract(raw: const u8[:], win: bool, binary: u8[>..]&) -> bool {
    if raw.len == 0 || raw.len > MAX_ARCHIVE || binary.len > 0 { return false; }
    if win {
        var book = opc::Book { .. };
        if !opc::open_archive(raw, book, MAX_ARCHIVE, MAX_BINARY + 16777216) { return false; }
        var selected = -1;
        for part, i in book.parts {
            let key = opc::name(book, i);
            if path::base(key) != "moli.exe" { continue; }
            if selected >= 0 || part.size < 1 || part.size > MAX_BINARY { return false; }
            selected = i;
        }
        if selected < 0 { return false; }
        binary.append(opc::read(book, opc::name(book, selected)));
    } else {
        var data: u8[>..] = [];
        var archive = tar::Archive { .. };
        if gzip::decompress(raw, MAX_BINARY + 16777216, data) <= 0 || !tar::parse(data, archive) { return false; }
        var selected = -1;
        for i in tar::entry_count(archive) {
            let key = tar::entry_name(archive, i);
            if !zip::is_safe_path(key) { return false; }
            if path::base(key) != "moli" { continue; }
            let entry = archive.entries[i];
            if selected >= 0 || entry.typeflag != tar::TYPE_FILE || entry.size < 1 || entry.size > MAX_BINARY { return false; }
            selected = i;
        }
        if selected < 0 { return false; }
        binary.append(tar::entry_data(data, archive, selected));
    }
    return true;
}

fn cached(dir: const u8[:], v: const u8[:], platform: const u8[:], expected: const u8[:]) -> bool {
    let file = config::join_path(dir, binary_name());
    var receipt: u8[>..] = [];
    if stat_kind(dir, false) != 2 || stat_kind(file, false) != 1 || !executable(file) ||
       !store::read_bounded(config::join_path(dir, "receipt.json"), 16384, receipt) { return false; }
    var table: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let record, err = json::parse(receipt, table, decoded);
    if err.len > 0 || value::text(record, "schema") != RECEIPT || value::text(record, "version") != v ||
       value::text(record, "target") != platform || value::text(record, "archive_sha256") != expected { return false; }
    var binary: u8[>..] = [];
    return store::read_bounded(file, MAX_BINARY, binary) && binary.len > 0 &&
        digest(binary)[..] == value::text(record, "binary_sha256");
}

fn acquire(root: const u8[:], deadline: i64, token: sync::CancelToken) -> u64 {
    let file = config::join_path(root, ".install.lock");
    if stat_kind(file, false) == 0 && !append_file(file, "") { return 0; }
    while !sync::cancel_token_is_canceled(token) && time::monotonic_ns() < deadline {
        if stat_kind(file, false) != 1 { return 0; }
        let handle = filelock::acquire(file, true);
        if handle != 0 { return handle; }
        sleep_ms(50);
    }
    return 0;
}

// Called under the shared installation lock. Only publish a binary for
// which the archive was pinned and exactly one executable member existed.
fn publish(dir: const u8[:], v: const u8[:], platform: const u8[:], expected: const u8[:], raw: const u8[:]) -> bool {
    if !valid_version(v) || pinned(platform).len == 0 || raw.len > MAX_ARCHIVE || digest(raw)[..] != expected ||
       stat_kind(dir, false) != 2 { return false; }
    var binary: u8[>..] = [];
    if !extract(raw, ends_with(platform, "-msvc"), binary) { return false; }
    let file = config::join_path(dir, binary_name());
    let receipt = config::join_path(dir, "receipt.json");
    for target_file in [file[..], receipt[..]] {
        let kind = stat_kind(target_file, false);
        if kind != 0 && kind != 1 { return false; }
    }
    let info = str("{\"schema\":\"", RECEIPT, "\",\"version\":\"", v, "\",\"target\":\"", platform,
        "\",\"archive_sha256\":\"", expected, "\",\"binary_sha256\":\"", digest(binary)[..], "\"}");
    let temp = config::join_path(dir, store::unique());
    defer delete_file(temp);
    return store::write_private(temp, binary) && chmod(temp, 448) && sync_file(temp) && rename_file(temp, file) &&
        store::write_private(receipt, info) && sync_file(receipt) && cached(dir, v, platform, expected);
}
