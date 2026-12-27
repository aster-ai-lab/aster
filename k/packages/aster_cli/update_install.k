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
import .update_progress;

const MAX_ARCHIVE = 536870912;
const MAX_EXPANDED = 1207959552;
const COUNT = 7;
const DEPLOY = 5;
const INVALID = "invalid Aster CLI pair archive";

root struct Package {
    windows: bool = false,
    current: bool = false,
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

fn member_index(name: const u8[:], windows: bool) -> i64 {
    for i in COUNT {
        if name == member(i, windows) { return i; }
    }
    return -1;
}

fn inventory(seen: bool[7], count: i64) -> const u8[:] {
    if !seen[3] || !seen[4] { return "release archive is incomplete: archive did not contain both aster-cli binaries"; }
    if !seen[0] || !seen[1] || !seen[2] { return "release archive is incomplete: archive did not contain embedding assets"; }
    if !seen[5] || !seen[6] || count != COUNT { return INVALID; }
    return "";
}

fn matches(file: const u8[:], bytes: const u8[:]) -> bool {
    let info, valid = os::lstat(file);
    if !valid || info.kind != 1 || info.size != bytes.len { return false; }
    let fd = os_reader::open(file);
    if fd == 0 { return false; }
    defer os_reader::close(fd);
    var data: u8[>..] = [];
    var pos = 0;
    while pos < bytes.len {
        data.clear();
        let n = os_reader::read(fd, data, min(65536, bytes.len - pos));
        if n <= 0 || data[..] != bytes[pos..pos+n] { return false; }
        pos += n;
    }
    return true;
}

fn read_member(pkg: Package&, name: const u8[:], bytes: const u8[:]) -> bool {
    let index = member_index(name, pkg.windows);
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
        if pkg.current && !matches(config::join_path(path::dir(pkg.stage), name), bytes) { pkg.current = false; }
        let line = str(digest[..], "  ", name, "\n");
        if index == 3 { pkg.hashes.append(line[..]); }
        else { pkg.hashes = str(line[..], pkg.hashes[..]); }
    }
    let file = config::join_path(pkg.stage, name);
    return write_file(file, bytes) && (pkg.windows || chmod(file, if index < 3 { 420 } else { 493 })) && sync_file(file);
}

fn unpack(pkg: Package&, raw: const u8[:]) -> const u8[:] {
    var seen: bool[7] = [false; 7];
    if pkg.windows {
        var archive = opc::Book { .. };
        if !opc::open_archive(raw, archive, MAX_ARCHIVE, MAX_EXPANDED) || archive.parts.len > COUNT { return INVALID; }
        for i in archive.parts.len {
            let index = member_index(opc::name(archive, i), true);
            if index >= 0 { seen[index] = true; }
        }
        let reason = inventory(seen, archive.parts.len);
        if reason.len > 0 { return reason; }
        // Published ZIPs have no comment and contain Unix regular-file attributes.
        let end = raw.len - 22;
        if zip::read_u32_le(raw, end) != zip::SIG_EOCD || zip::read_u16_le(raw, end + 20) != 0 { return INVALID; }
        var pos: i64 = zip::read_u32_le(raw, end + 16);
        for i in archive.parts.len {
            if pos + 46 > end || zip::read_u32_le(raw, pos) != zip::SIG_CD ||
               (zip::read_u16_le(raw, pos + 40) & 65024) != 32768 { return INVALID; }
            let name = opc::name(archive, i);
            if !read_member(pkg, name, opc::read(archive, name)) { return INVALID; }
            pos += 46 + name.len + zip::read_u16_le(raw, pos + 30) + zip::read_u16_le(raw, pos + 32);
        }
        return if pos == end { "" } else { INVALID };
    }
    var data: u8[>..] = [];
    var archive = tar::Archive { .. };
    if gzip::decompress(raw, MAX_EXPANDED, data) <= 0 || !tar::parse(data, archive) ||
       archive.entries.len > 2 * COUNT { return INVALID; }
    // A legacy tar may also carry per-file PAX headers. Include only regular
    // files in the diagnostic. Extra records still fail the exact inventory.
    for item, i in archive.entries {
        if item.typeflag != tar::TYPE_FILE { continue; }
        let index = member_index(tar::entry_name(archive, i), false);
        if index >= 0 { seen[index] = true; }
    }
    let reason = inventory(seen, archive.entries.len);
    if reason.len > 0 { return reason; }
    var last = 0;
    for item, i in archive.entries {
        let name = tar::entry_name(archive, i);
        let binary = name == "aster" || name == "aster-acp";
        if item.typeflag != tar::TYPE_FILE || (item.mode & 3584) != 0 || (binary && (item.mode & 64) == 0) ||
           !read_member(pkg, name, tar::entry_data(data, archive, i)) {
            return INVALID;
        }
        last = item.data_off + ((item.size + 511) / 512) * 512;
    }
    if data.len < last + 1024 { return INVALID; }
    for byte in data[last..] { if byte != 0 { return INVALID; } }
    return "";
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
    // Identical binaries may still need the embedding files repaired.
    let count = if pkg.current { 3 } else { DEPLOY };
    var backed: bool[5] = [false; 5];
    var moved: bool[5] = [false; 5];
    for i in count {
        let file = config::join_path(folder, member(i, pkg.windows));
        let kind = stat_kind(file, false);
        if kind != 0 && kind != 1 { return false; }
    }
    var ok = true;
    for i in count {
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
        for k in count {
            let i = count-1-k;
            let dest = config::join_path(folder, member(i, pkg.windows));
            if moved[i] && !os::delete_file(dest) { keep = true; }
            if backed[i] && !rename_file(config::join_path(pkg.stage, str("previous-", i)), dest) { keep = true; }
        }
    }
    return ok;
}

// An installer or launcher can exec the CLI on behalf of its own pair.
// Match the invoked path for updates only. ACP discovery still uses the
// executable image to locate its verified sibling.
fn destination(windows: bool, folder: u8[>..]&) -> bool {
    var invoked: u8[>..] = [];
    arg(0, invoked);
    let name = member(4, windows);
    if invoked.len > name.len && path::base(invoked) == name && stat_kind(invoked, true) == 1 {
        return realpath(path::dir(invoked), folder);
    }
    var image: u8[>..] = [];
    if !product::executable(image) || path::base(image) != name { return false; }
    folder.append(path::dir(image));
    return true;
}

fn install(raw: const u8[:], sha: const u8[:], running: const u8[:], version: const u8[:], windows: bool, force: bool) -> i32 {
    updatebar::show("Verifying archive...");
    var actual: u8[>..] = [];
    crypto::sha256_hex(raw, actual);
    if sha != actual[..] { return updatebar::fail("channel checksum mismatch"); }
    updatebar::show("Extracting...");
    var folder: u8[>..] = [];
    if !destination(windows, folder) { return updatebar::fail("cannot locate the installed Aster CLI pair"); }
    let lock = config::join_path(folder, ".aster-install.lock");
    if !os_detail::make_dir_exclusive(lock) { return updatebar::fail("another pair installation needs to finish"); }
    defer delete_dir(lock);
    var pkg = Package { windows: windows, current: !force, .. };
    pkg.stage = config::join_path(folder, str(".aster-install.", store::unique()[..]));
    if !os_detail::make_dir_exclusive(pkg.stage) { return updatebar::fail("cannot create update staging directory"); }
    var keep = false;
    defer {
        if !keep { os::remove_dir_all(pkg.stage); }
        else { write_stderr(str("Update recovery needs attention. Backup retained at ", pkg.stage[..], "\n")); }
    }
    if (!windows && !chmod(pkg.stage, 448)) || !make_dir(config::join_path(pkg.stage, "embedding")) {
        return updatebar::fail(INVALID);
    }
    let reason = unpack(pkg, raw);
    if reason.len > 0 { return updatebar::fail(reason); }
    updatebar::show("Verifying components...");
    if pkg.sums[..] != pkg.hashes[..] { return updatebar::fail("paired binary checksum mismatch"); }
    if !identity(pkg.stamp, running) || !probe(pkg, 4, "--build-id", pkg.stamp) ||
       !probe(pkg, 3, "--build-id", pkg.stamp) { return updatebar::fail("paired binary source identity mismatch"); }
    if !probe(pkg, 4, "--version", str("aster ", version)) { return updatebar::fail("release binary version mismatch"); }
    if !pkg.current { updatebar::show("Installing..."); }
    let model = config::join_path(folder, "embedding");
    let empty = stat_kind(model, false) == 0;
    if (empty && !make_dir(model)) || stat_kind(model, false) != 2 || !promote(pkg, folder, keep) {
        if empty { delete_dir(model); }
        return updatebar::fail("could not install Aster CLI pair");
    }
    updatebar::finish();
    if pkg.current {
        return cmdout::write(str("Aster CLI pair is current\nrelease=aster-cli-v", version,
            "\nlatest=", version, "\nidentity=", pkg.stamp[..], "\n"));
    }
    return cmdout::write(str("Installed Aster CLI pair v", version, " into ", folder[..], "\nidentity=", pkg.stamp[..],
        "\naster=", config::join_path(folder, member(4, windows))[..],
        "\naster-acp=", config::join_path(folder, member(3, windows))[..], "\n"));
}
