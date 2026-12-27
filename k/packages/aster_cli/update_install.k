// Verify the complete published distribution before replacing any live file.
// Keep the same sibling lock as scripts/install.sh and promote the CLI last.
namespace pairinstall;
import std;
import os;
import path;
import sync;
import crypto;
import archive.tar;
import archive.zip;
import compress.gzip;
import aster_os;
import aster_embedding;
import aster_office.container;
import aster_core.store;
import aster_core.process;
import aster_core.config_paths;
import .command_output;

const MAX_ARCHIVE = 536870912;
const MAX_EXPANDED = 1207959552;
const COUNT = 7;
const DEPLOY = 5;
const INVALID = "invalid Aster CLI pair archive";

root struct Package {
    windows: bool = false,
    seen: bool[7] = [false; 7],
    stamp: u8[>..] = [],
    sums: u8[>..] = [],
    hashes: u8[>..] = [],
    stage: u8[>..] = [],
}

fn member(i: i64, windows: bool) -> const u8[:] {
    if i == 0 { return "embedding/potion-code-16M-v2.config.json"; }
    if i == 1 { return "embedding/potion-code-16M-v2.tokenizer.json"; }
    if i == 2 { return "embedding/potion-code-16M-v2.safetensors"; }
    if i == 3 { return if windows { "aster-acp.exe" } else { "aster-acp" }; }
    if i == 4 { return if windows { "aster.exe" } else { "aster" }; }
    if i == 5 { return "BUILD_ID"; }
    return "SHA256SUMS";
}

fn read_member(pkg: Package&, name: const u8[:], bytes: const u8[:]) -> bool {
    var index = -1;
    for i in COUNT {
        if name == member(i, pkg.windows) { index = i; break; }
    }
    if index < 0 || pkg.seen[index] || bytes.len < 1 { return false; }
    pkg.seen[index] = true;
    if index >= DEPLOY {
        if bytes.len > 512 || contains(bytes, 0) { return false; }
        if index == 5 {
            if bytes.len <= 1 || !ends_with(bytes, "\n") { return false; }
            pkg.stamp.append(bytes[..bytes.len-1]);
        }
        else { pkg.sums.append(bytes); }
        return true;
    }
    if bytes.len > (if index < 3 { 67108864 } else { 536870912 }) { return false; }
    var digest: u8[>..] = [];
    crypto::sha256_hex(bytes, digest);
    if index < 3 {
        let expected = if index == 0 { embedding::CONFIG } else if index == 1 { embedding::TOKENS } else { embedding::WEIGHTS };
        if digest[..] != expected { return false; }
    } else {
        let line = str(digest[..], "  ", name, "\n");
        if index == 3 { pkg.hashes.append(line[..]); }
        else { pkg.hashes = str(line[..], pkg.hashes[..]); }
    }
    let file = config::join_path(pkg.stage, name);
    return write_file(file, bytes) && (pkg.windows || chmod(file, if index < 3 { 420 } else { 493 })) && sync_file(file);
}

fn unpack(pkg: Package&, raw: const u8[:]) -> bool {
    if pkg.windows {
        var archive = opc::Book { .. };
        if !opc::open_archive(raw, archive, MAX_ARCHIVE, MAX_EXPANDED) || archive.parts.len != COUNT { return false; }
        // Published ZIPs have no comment and contain Unix regular-file attributes.
        let end = raw.len - 22;
        if zip::read_u32_le(raw, end) != zip::SIG_EOCD || zip::read_u16_le(raw, end + 20) != 0 { return false; }
        var pos: i64 = zip::read_u32_le(raw, end + 16);
        for i in COUNT {
            if pos + 46 > end || zip::read_u32_le(raw, pos) != zip::SIG_CD ||
               (zip::read_u16_le(raw, pos + 40) & 65024) != 32768 { return false; }
            let name = opc::name(archive, i);
            if !read_member(pkg, name, opc::read(archive, name)) { return false; }
            pos += 46 + name.len + zip::read_u16_le(raw, pos + 30) + zip::read_u16_le(raw, pos + 32);
        }
        return pos == end;
    }
    var data: u8[>..] = [];
    var archive = tar::Archive { .. };
    if gzip::decompress(raw, MAX_EXPANDED, data) <= 0 || !tar::parse(data, archive) ||
       archive.entries.len != COUNT { return false; }
    var last = 0;
    for item, i in archive.entries {
        let name = tar::entry_name(archive, i);
        let binary = name == "aster" || name == "aster-acp";
        if item.typeflag != tar::TYPE_FILE || (item.mode & 3584) != 0 || (binary && (item.mode & 64) == 0) ||
           !read_member(pkg, name, tar::entry_data(data, archive, i)) {
            return false;
        }
        last = item.data_off + ((item.size + 511) / 512) * 512;
    }
    if data.len < last + 1024 { return false; }
    for byte in data[last..] { if byte != 0 { return false; } }
    return true;
}

fn identity(stamp: const u8[:], running: const u8[:]) -> bool {
    let prefix = "aster-cli-pair-v1:";
    let split = prefix.len + 40;
    if stamp.len <= split+1 || !starts_with(stamp, prefix) || stamp[split] != ':' ||
       running.len != stamp.len || !starts_with(running, prefix) || running[split..] != stamp[split..] { return false; }
    for c in stamp[prefix.len..split] { if !contains("abcdef0123456789", c) { return false; } }
    return true;
}

fn probe(pkg: const Package&, i: i64, flag: const u8[:], expected: const u8[:]) -> bool {
    let app = config::join_path(pkg.stage, member(i, pkg.windows));
    var out: u8[>..] = [];
    var err: u8[>..] = [];
    let argv = str(app[..], "\0", flag, "\0\0");
    if process::run(argv, pkg.stage, "\n", 20000, 8192, sync::cancel_token_none(), out, err) != 0 { return false; }
    let result = trim(out[..]);
    return result == expected || (flag == "--version" && starts_with(result, str(expected, " (")) && ends_with(result, ")"));
}

fn promote(pkg: const Package&, folder: const u8[:], keep: bool&) -> bool {
    var backed: bool[5] = [false; 5];
    var moved: bool[5] = [false; 5];
    for i in DEPLOY {
        let file = config::join_path(folder, member(i, pkg.windows));
        let kind = stat_kind(file, false);
        if kind != 0 && kind != 1 { return false; }
    }
    var ok = true;
    for i in DEPLOY {
        let name = member(i, pkg.windows);
        let dest = config::join_path(folder, name);
        if stat_kind(dest, false) != 0 {
            let backup = config::join_path(pkg.stage, str("previous-", i));
            if !rename_file(dest, backup) { ok = false; break; }
            backed[i] = true;
        }
        if !rename_file(config::join_path(pkg.stage, name), dest) { ok = false; break; }
        moved[i] = true;
    }
    if !ok {
        for k in DEPLOY {
            let i = DEPLOY-1-k;
            let dest = config::join_path(folder, member(i, pkg.windows));
            if moved[i] && !os::delete_file(dest) { keep = true; }
            if backed[i] && !rename_file(config::join_path(pkg.stage, str("previous-", i)), dest) { keep = true; }
        }
    }
    return ok;
}

fn install(raw: const u8[:], sha: const u8[:], running: const u8[:], version: const u8[:], windows: bool) -> i32 {
    var actual: u8[>..] = [];
    crypto::sha256_hex(raw, actual);
    if sha != actual[..] { return cmdout::fail("release archive checksum mismatch"); }
    var image: u8[>..] = [];
    if !product::executable(image) || path::base(image) != member(4, windows) {
        return cmdout::fail("cannot locate the installed Aster CLI pair");
    }
    let folder = path::dir(image);
    let lock = config::join_path(folder, ".aster-install.lock");
    if !os_detail::make_dir_exclusive(lock) { return cmdout::fail("another pair installation needs to finish"); }
    defer delete_dir(lock);
    var pkg = Package { windows: windows, .. };
    pkg.stage = config::join_path(folder, str(".aster-install.", store::unique()[..]));
    if !os_detail::make_dir_exclusive(pkg.stage) { return cmdout::fail("cannot create update staging directory"); }
    var keep = false;
    defer {
        if !keep { os::remove_dir_all(pkg.stage); }
        else { write_stderr(str("Update recovery needs attention. Backup retained at ", pkg.stage[..], "\n")); }
    }
    if (!windows && !chmod(pkg.stage, 448)) || !make_dir(config::join_path(pkg.stage, "embedding")) ||
       !unpack(pkg, raw) { return cmdout::fail(INVALID); }
    if pkg.sums[..] != pkg.hashes[..] { return cmdout::fail("paired binary checksum mismatch"); }
    if !identity(pkg.stamp, running) || !probe(pkg, 4, "--build-id", pkg.stamp) ||
       !probe(pkg, 3, "--build-id", pkg.stamp) { return cmdout::fail("paired binary source identity mismatch"); }
    if !probe(pkg, 4, "--version", str("aster ", version)) { return cmdout::fail("release binary version mismatch"); }
    let model = config::join_path(folder, "embedding");
    let empty = stat_kind(model, false) == 0;
    if (empty && !make_dir(model)) || stat_kind(model, false) != 2 || !promote(pkg, folder, keep) {
        if empty { delete_dir(model); }
        return cmdout::fail("could not install Aster CLI pair");
    }
    return cmdout::write(str("Installed Aster CLI pair ", version, "\n"));
}
